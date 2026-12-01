// node --test host/governor/policy.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULTS,
  busyCores,
  containerCores,
  freeMemoryPct,
  memoryStalled,
  nextCpuBudget,
  nextMemoryBudget,
  parseMeminfo,
  parsePressure,
  pickDockerSocket,
  smooth,
} from './policy.mjs';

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

// --- Linux ------------------------------------------------------------------------

const MEMINFO = `MemTotal:       16330000 kB
MemFree:          812000 kB
MemAvailable:    3266000 kB
Buffers:          120000 kB
Cached:          2400000 kB
`;

test('Linux free memory is MemAvailable over MemTotal, not MemFree', () => {
  const m = parseMeminfo(MEMINFO);
  assert.deepEqual(m, { totalKb: 16330000, availableKb: 3266000 });
  assert.equal(freeMemoryPct(m), 20);
  assert.equal(freeMemoryPct(parseMeminfo('')), 100, 'an unreadable meminfo never invents pressure');
  assert.equal(freeMemoryPct({ totalKb: 100, availableKb: 150 }), 100);
});

const PSI = (some, full = 0) =>
  `some avg10=${some} avg60=1.00 avg300=0.50 total=123456\nfull avg10=${full} avg60=0.00 avg300=0.00 total=999\n`;

test('pressure stall information is read from /proc/pressure/memory', () => {
  const p = parsePressure(PSI('12.50', '3.25'));
  assert.equal(p.some.avg10, 12.5);
  assert.equal(p.some.avg60, 1);
  assert.equal(p.full.avg10, 3.25);
  assert.equal(parsePressure(''), null, 'no PSI on this kernel');
  assert.equal(parsePressure('garbage'), null);
  assert.equal(memoryStalled(parsePressure(PSI('12.50')), cfg), true);
  assert.equal(memoryStalled(parsePressure(PSI('0.40')), cfg), false);
  assert.equal(memoryStalled(null, cfg), false, 'without PSI, meminfo alone decides');
});

test('memory stalls are pressure even with memory available, and hold it until they stop', () => {
  let m = nextMemoryBudget({ hostFreePct: 60, stalled: true, apiMemoryMb: 900 }, { pressure: false }, cfg);
  assert.equal(m.memoryPressure, true);
  assert.equal(m.memoryMb, 900);
  m = nextMemoryBudget({ hostFreePct: 60, stalled: true, apiMemoryMb: 900 }, m.state, cfg);
  assert.equal(m.memoryPressure, true, 'still stalling');
  m = nextMemoryBudget({ hostFreePct: 60, stalled: false, apiMemoryMb: 900 }, m.state, cfg);
  assert.equal(m.memoryPressure, false);
  m = nextMemoryBudget({ hostFreePct: 60, apiMemoryMb: 900 }, { pressure: false }, cfg);
  assert.equal(m.memoryPressure, false, 'macOS passes no stall reading at all');
});

test('the Docker socket is found where each platform keeps it', () => {
  const at = (...present) => (p) => present.includes(p);
  assert.equal(pickDockerSocket({ env: { DOCKER_SOCKET: '/x.sock' }, platform: 'linux', exists: at() }), '/x.sock');
  assert.equal(pickDockerSocket({ env: { DOCKER_HOST: 'unix:///run/user/1000/docker.sock' }, platform: 'linux' }), '/run/user/1000/docker.sock');
  assert.equal(
    pickDockerSocket({ env: { DOCKER_HOST: 'tcp://10.0.0.1:2375' }, platform: 'linux', exists: at('/var/run/docker.sock') }),
    '/var/run/docker.sock',
    'only a unix socket can be used'
  );
  assert.equal(pickDockerSocket({ platform: 'linux', home: '/home/a', exists: at('/var/run/docker.sock') }), '/var/run/docker.sock');
  assert.equal(
    pickDockerSocket({ env: { XDG_RUNTIME_DIR: '/run/user/1000' }, platform: 'linux', home: '/home/a', exists: at('/run/user/1000/docker.sock') }),
    '/run/user/1000/docker.sock',
    'rootless Docker'
  );
  assert.equal(
    pickDockerSocket({ platform: 'linux', home: '/home/a', exists: at('/home/a/.docker/desktop/docker.sock') }),
    '/home/a/.docker/desktop/docker.sock',
    'Docker Desktop for Linux'
  );
  assert.equal(
    pickDockerSocket({ platform: 'darwin', home: '/Users/a', exists: at('/Users/a/.docker/run/docker.sock', '/var/run/docker.sock') }),
    '/Users/a/.docker/run/docker.sock'
  );
  assert.equal(pickDockerSocket({ platform: 'linux', home: '/home/a' }), '/var/run/docker.sock', 'nothing found: the usual path');
});
