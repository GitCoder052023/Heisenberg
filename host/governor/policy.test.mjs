// node --test host/governor/policy.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DEFAULTS, busyCores, containerCores, nextCpuBudget, nextMemoryBudget, smooth } from './policy.mjs';

const cfg = { ...DEFAULTS, minCpus: 1, maxCpus: 4, reserveCpus: 2, raiseCooldownMs: 20000, stepCpus: 0.5 };

test('an idle machine gives the app its full ceiling', () => {
  const r = nextCpuBudget({ hostCores: 10, hostBusyCores: 0.5, apiCores: 0, now: 0 }, { others: null, applied: null }, cfg);
  assert.equal(r.cpus, 4);
});

test('a busy machine cuts the app at once, keeping the reserve free', () => {
  const r = nextCpuBudget({ hostCores: 10, hostBusyCores: 6.2, apiCores: 0.2, now: 0 }, { others: null, applied: 4 }, cfg);
  // 10 cores - 6 others - 2 reserve = 2
  assert.equal(r.cpus, 2);
  assert.equal(r.apply, true);
});

test('never below the floor, even when the machine is saturated', () => {
  const r = nextCpuBudget({ hostCores: 4, hostBusyCores: 4, apiCores: 0, now: 0 }, { others: null, applied: 4 }, cfg);
  assert.equal(r.cpus, 1);
});

test('the app does not count against itself', () => {
  const r = nextCpuBudget({ hostCores: 10, hostBusyCores: 4.5, apiCores: 4, now: 0 }, { others: null, applied: 4 }, cfg);
  assert.equal(r.cpus, 4);
});

test('cores come back only after the cooldown', () => {
  let state = { others: 6, applied: 2, raisedAt: 0 };
  const early = nextCpuBudget({ hostCores: 10, hostBusyCores: 0, apiCores: 0, now: 5000 }, { ...state, raisedAt: 1000 }, cfg);
  assert.equal(early.apply, false);
  assert.equal(early.cpus, 2);
  const later = nextCpuBudget({ hostCores: 10, hostBusyCores: 0, apiCores: 0, now: 30000 }, { ...state, raisedAt: 1000 }, cfg);
  assert.equal(later.apply, true);
  assert.ok(later.cpus > 2);
});

test('smoothing rises fast and falls slowly', () => {
  assert.ok(smooth(0, 10, cfg) >= 6);
  assert.ok(smooth(10, 0, cfg) >= 8);
});

test('memory pressure has hysteresis', () => {
  let m = nextMemoryBudget({ hostFreePct: 15, apiMemoryMb: 900 }, { pressure: false }, cfg);
  assert.equal(m.memoryPressure, true);
  assert.equal(m.memoryMb, 900);
  m = nextMemoryBudget({ hostFreePct: 25, apiMemoryMb: 900 }, m.state, cfg);
  assert.equal(m.memoryPressure, true, 'still under pressure between the thresholds');
  m = nextMemoryBudget({ hostFreePct: 35, apiMemoryMb: 900 }, m.state, cfg);
  assert.equal(m.memoryPressure, false);
  assert.equal(m.memoryMb, cfg.maxMemoryMb);
});

test('busyCores and containerCores read their samples', () => {
  const t = (user, idle) => ({ times: { user, nice: 0, sys: 0, idle, irq: 0 } });
  assert.equal(busyCores([t(0, 0), t(0, 0)], [t(50, 50), t(100, 0)]), 1.5);
  const s = (cpu, sys) => ({ cpu_stats: { cpu_usage: { total_usage: cpu }, system_cpu_usage: sys, online_cpus: 4 } });
  assert.equal(containerCores(s(0, 0), s(50, 100)), 2);
  assert.equal(containerCores(null, s(1, 1)), 0);
});
