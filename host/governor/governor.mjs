#!/usr/bin/env node
/**
 * ============================================================================
 * Heisenberg resource governor
 * ============================================================================
 * Lets the backend share the machine with whoever uses it. Every few seconds it
 * measures how much CPU the rest of the machine is using (a build, a game, a
 * video call, the CI runners) and how much memory is free, and:
 *
 *   1. sets the app container's CPU ceiling live (`docker update --cpus`
 *      through the Docker API): the backend never takes the cores someone at
 *      the keyboard is using, and gets them back when they stop;
 *   2. writes a budget file the app may read (mounted read-only at
 *      /run/heisenberg/budget/budget.json): its CPU and memory budget and
 *      whether the host is short of memory. An app that sizes its worker pool
 *      or caches can follow it; one that ignores it is still capped by (1).
 *
 * Policy: host/governor/policy.mjs (pure, tested). Runs as the launchd agent
 * (macOS) or systemd user unit (Linux) <HB_AGENT_PREFIX>.governor (hb agents
 * install); needs only Node and the Docker socket, no npm packages.
 *
 * Measured per platform:
 *   CPU      os.cpus() on both
 *   memory   macOS: kern.memorystatus_level (what memory_pressure calls "free
 *            percentage"). Linux: MemAvailable / MemTotal from /proc/meminfo,
 *            and memory stalls from /proc/pressure/memory where the kernel has
 *            PSI (4.20+; some distributions boot with psi=0, and then only
 *            meminfo counts).
 *
 *   node governor.mjs                      run (the agent)
 *   node governor.mjs --once --dry-run     one measurement, change nothing, print it
 *   node governor.mjs --status             what it last decided
 *
 * Settings (environment; the agent passes them from heisenberg.json):
 *   HB_APP_CPUS            ceiling (default 4)      HB_APP_CPUS_MIN   floor (default 1)
 *   HB_APP_MEMORY          memory ceiling (default 2g)
 *   HB_HOST_RESERVE_CPUS   cores kept free for the machine's owner (default 2)
 *   HB_COMPOSE_PROJECT     the app's compose project
 *   HB_STATE               where budget/budget.json is written
 *   HB_GOVERNOR_INTERVAL_MS  (default 5000)
 *   DOCKER_SOCKET          the Docker API socket. Unset: a unix:// DOCKER_HOST,
 *                          else ~/.docker/run/docker.sock then /var/run/docker.sock
 *                          on macOS; /var/run/docker.sock, then
 *                          $XDG_RUNTIME_DIR/docker.sock (rootless), then
 *                          ~/.docker/desktop/docker.sock on Linux
 * ============================================================================
 */
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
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
} from './policy.mjs';

const argv = process.argv.slice(2);
const opt = (name) => {
  const i = argv.indexOf(`--${name}`);
  return i >= 0 ? argv[i + 1] : undefined;
};
const has = (name) => argv.includes(`--${name}`);

function memoryMb(spec, fallback) {
  if (!spec) return fallback;
  const m = /^(\d+(?:\.\d+)?)\s*([kmg]?)b?$/i.exec(String(spec).trim());
  if (!m) return fallback;
  const n = Number(m[1]);
  const unit = m[2].toLowerCase();
  return Math.round(unit === 'g' ? n * 1024 : unit === 'k' ? n / 1024 : unit === 'm' ? n : n / 1024 / 1024);
}
const num = (v, fallback) => (v !== undefined && v !== '' && Number.isFinite(Number(v)) ? Number(v) : fallback);

const cfg = {
  ...DEFAULTS,
  intervalMs: num(process.env.HB_GOVERNOR_INTERVAL_MS, DEFAULTS.intervalMs),
  maxCpus: num(process.env.HB_APP_CPUS, DEFAULTS.maxCpus),
  minCpus: num(process.env.HB_APP_CPUS_MIN, DEFAULTS.minCpus),
  reserveCpus: num(process.env.HB_HOST_RESERVE_CPUS, DEFAULTS.reserveCpus),
  maxMemoryMb: memoryMb(process.env.HB_APP_MEMORY, DEFAULTS.maxMemoryMb),
};
const SOCKET = pickDockerSocket({
  env: process.env,
  platform: process.platform,
  home: os.homedir(),
  exists: (p) => {
    try {
      return fs.statSync(p).isSocket();
    } catch {
      return false;
    }
  },
});
const BUDGET_FILE =
  opt('budget-file') || path.join(process.env.HB_STATE || path.join(os.homedir(), '.heisenberg', 'app', 'state'), 'budget', 'budget.json');
const PROJECT = process.env.HB_COMPOSE_PROJECT || 'hb-app';
const DRY = has('dry-run');

const log = (event, fields = {}) => console.log(JSON.stringify({ ts: new Date().toISOString(), event, ...fields }));

function docker(method, apiPath, body) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      { socketPath: SOCKET, method, path: `/v1.43${apiPath}`, headers: body ? { 'content-type': 'application/json' } : {}, timeout: 4000 },
      (res) => {
        let data = '';
        res.on('data', (c) => (data += c));
        res.on('end', () => {
          if (res.statusCode >= 300) return reject(new Error(`docker ${method} ${apiPath}: ${res.statusCode} ${data.slice(0, 200)}`));
          try {
            resolve(data ? JSON.parse(data) : null);
          } catch {
            resolve(null);
          }
        });
      }
    );
    req.on('timeout', () => req.destroy(new Error('docker API timed out')));
    req.on('error', reject);
    if (body) req.write(JSON.stringify(body));
    req.end();
  });
}

/** The app containers to govern: named ones, or the live colours of the compose project. */
async function targets() {
  const named = opt('containers');
  if (named) return named.split(',').filter(Boolean);
  const filters = encodeURIComponent(JSON.stringify({ label: [`com.docker.compose.project=${PROJECT}`], status: ['running'] }));
  const list = (await docker('GET', `/containers/json?filters=${filters}`)) || [];
  return list
    .filter((c) => /^app-(blue|green)$/.test(c.Labels?.['com.docker.compose.service'] || ''))
    .map((c) => c.Names[0].replace(/^\//, ''));
}

/** The host's memory: free percentage, and (Linux, with PSI) whether tasks stall on it. */
function hostMemory() {
  if (process.platform === 'darwin') {
    // What macOS's own memory_pressure reports as "free percentage".
    const level = Number(execFileSync('/usr/sbin/sysctl', ['-n', 'kern.memorystatus_level'], { encoding: 'utf8' }).trim());
    return { freePct: level, stalled: false, stallPct: null };
  }
  const freePct = freeMemoryPct(parseMeminfo(fs.readFileSync('/proc/meminfo', 'utf8')));
  let psi = null;
  try {
    psi = parsePressure(fs.readFileSync('/proc/pressure/memory', 'utf8'));
  } catch {
    // No PSI (an older kernel, or booted with psi=0): MemAvailable alone decides.
  }
  return { freePct, stalled: memoryStalled(psi, cfg), stallPct: psi ? psi.some.avg10 : null };
}

function containerMemoryMb(stats) {
  const m = stats?.memory_stats;
  if (!m?.usage) return 0;
  // cgroup v2 counts reclaimable page cache in `usage`; it is not the app's.
  const cache = m.stats?.inactive_file ?? m.stats?.total_inactive_file ?? 0;
  return (m.usage - cache) / 1024 / 1024;
}

function writeBudget(budget) {
  if (DRY) return;
  fs.mkdirSync(path.dirname(BUDGET_FILE), { recursive: true });
  const tmp = `${BUDGET_FILE}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(budget));
  fs.renameSync(tmp, BUDGET_FILE);
}

let cpuState = { others: null, applied: null, raisedAt: 0 };
let memState = { pressure: false };
let prevCpus = os.cpus();
const prevStats = new Map();
let lastHeartbeat = 0;
let primed = false;

async function tick() {
  const names = await targets();
  const cpusNow = os.cpus();
  const hostBusy = busyCores(prevCpus, cpusNow);
  prevCpus = cpusNow;

  let apiCores = 0;
  let apiMemoryMb = 0;
  for (const name of names) {
    const stats = await docker('GET', `/containers/${name}/stats?stream=false&one-shot=true`).catch(() => null);
    apiCores += containerCores(prevStats.get(name), stats);
    apiMemoryMb += containerMemoryMb(stats);
    if (stats) prevStats.set(name, stats);
  }
  for (const key of prevStats.keys()) if (!names.includes(key)) prevStats.delete(key);
  // Usage is measured between two samples: the first tick only takes them.
  if (!primed) {
    primed = true;
    return;
  }

  const now = Date.now();
  const cpu = nextCpuBudget({ hostCores: cpusNow.length, hostBusyCores: hostBusy, apiCores, now }, cpuState, cfg);
  const memory = hostMemory();
  const freePct = memory.freePct;
  const mem = nextMemoryBudget({ hostFreePct: freePct, stalled: memory.stalled, apiMemoryMb }, memState, cfg);
  const changed = cpu.cpus !== cpuState.applied || mem.memoryPressure !== memState.pressure;
  cpuState = cpu.state;
  memState = mem.state;

  if (cpu.apply && !DRY) {
    for (const name of names) {
      await docker('POST', `/containers/${name}/update`, { NanoCpus: Math.round(cpu.cpus * 1e9) }).catch((err) =>
        log('governor.apply.failed', { container: name, error: err.message })
      );
    }
  }

  const budget = {
    cpus: cpu.cpus,
    memoryMb: mem.memoryMb,
    memoryPressure: mem.memoryPressure,
    at: new Date(now).toISOString(),
    host: {
      cores: cpusNow.length,
      busyCores: +hostBusy.toFixed(2),
      othersCores: +cpu.others.toFixed(2),
      reserveCpus: cfg.reserveCpus,
      freeMemoryPct: +freePct.toFixed(1),
      ...(memory.stallPct === null ? {} : { memoryStallPct: memory.stallPct }),
    },
    api: { containers: names, cores: +apiCores.toFixed(2), memoryMb: Math.round(apiMemoryMb) },
  };
  writeBudget(budget);
  if (changed || has('once') || now - lastHeartbeat > 300000) {
    lastHeartbeat = now;
    log(changed ? 'governor.budget.changed' : 'governor.budget', budget);
  }
}

/** One line for `hb status`: what the governor last decided. */
function printStatus() {
  try {
    const b = JSON.parse(fs.readFileSync(BUDGET_FILE, 'utf8'));
    const age = Math.round((Date.now() - Date.parse(b.at)) / 1000);
    const stale = age > 30 ? ` -- STALE (${age}s old; the app has fallen back to its container limits)` : '';
    console.log(
      `API ceiling ${b.cpus} CPUs / ${b.memoryMb} MB; host busy ${b.host.busyCores} of ${b.host.cores} cores ` +
        `(others ${b.host.othersCores}, ${b.host.reserveCpus} kept free); ${b.host.freeMemoryPct}% memory free` +
        `${b.host.memoryStallPct === undefined ? '' : ` (stalled ${b.host.memoryStallPct}% of the last 10s)`}` +
        `${b.memoryPressure ? ' -- MEMORY PRESSURE' : ''}; ${age}s ago${stale}`
    );
  } catch {
    console.log(`no budget yet (${BUDGET_FILE})`);
  }
}

async function main() {
  if (has('status')) return printStatus();
  log('governor.started', { cfg, budgetFile: BUDGET_FILE, socket: SOCKET, dryRun: DRY });
  if (has('once')) {
    // Two samples are needed to measure usage over an interval.
    await tick().catch(() => {});
    await new Promise((r) => setTimeout(r, 1000));
    await tick();
    return;
  }
  for (;;) {
    await tick().catch((err) => log('governor.tick.failed', { error: err.message }));
    await new Promise((r) => setTimeout(r, cfg.intervalMs));
  }
}

main().catch((err) => {
  log('governor.failed', { error: err.message });
  process.exit(1);
});
