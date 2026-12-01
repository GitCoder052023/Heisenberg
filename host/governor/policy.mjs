/**
 * ============================================================================
 * Heisenberg resource governor -- the policy
 * ============================================================================
 * Pure functions, no I/O: given what the machine and the app are doing, how
 * much CPU and memory may the app use. governor.mjs measures and applies;
 * host/governor/policy.test.mjs exercises this file.
 *
 *   others     CPU the rest of the machine is using: everything busy minus
 *              the app itself (a game, a build, the CI runners, macOS)
 *   budget     cores - others - reserve, within [min, max]
 *
 * The reserve is CPU kept free for whoever is at the keyboard, so the backend
 * never takes the last cores even when it could. The budget is a ceiling, not
 * an allocation: the app holds only what its traffic needs (elastic workers)
 * and the ceiling only matters when traffic would push past it.
 *
 * Smoothing: "others" rises fast (a game starting must get its CPU back within
 * seconds) and falls slowly (a game's quiet moment must not hand the CPU back
 * and forth). Changes are applied in half-core steps.
 *
 * Memory is read the way each platform reports it: macOS's own "free
 * percentage" (kern.memorystatus_level), Linux's MemAvailable as a share of
 * MemTotal plus, where the kernel has it, pressure stall information
 * (/proc/pressure/memory). The parsers below take the files' text, so they are
 * as pure as the rest.
 * ============================================================================
 */

export const DEFAULTS = Object.freeze({
  intervalMs: 5000,
  minCpus: 1,
  maxCpus: 4,
  reserveCpus: 2,
  minMemoryMb: 768,
  maxMemoryMb: 2048,
  /** Host free-memory percentage below which the host is under memory pressure. */
  pressureFreePct: 20,
  /** ...and above which the pressure is over (hysteresis). */
  relievedFreePct: 30,
  /**
   * Linux only: tasks stalled on memory for at least this percentage of the
   * last 10 seconds (PSI "some avg10") is pressure too, however much memory
   * looks available. Reclaim thrashing shows there before MemAvailable drops.
   */
  stallPct: 10,
  riseAlpha: 0.6,
  fallAlpha: 0.15,
  /** A raise is applied at most this often; a cut, every tick. */
  raiseCooldownMs: 20000,
  stepCpus: 0.5,
});

/** Busy cores across the machine between two os.cpus() samples. */
export function busyCores(prev, next) {
  let busy = 0;
  let total = 0;
  for (let i = 0; i < Math.min(prev.length, next.length); i += 1) {
    const a = prev[i].times;
    const b = next[i].times;
    const t = (k) => b[k] - a[k];
    const all = t('user') + t('nice') + t('sys') + t('idle') + t('irq');
    if (all <= 0) continue;
    busy += (all - t('idle')) / all;
    total += 1;
  }
  return total ? busy : 0;
}

/** Cores a container used between two Docker stats samples. */
export function containerCores(prev, next) {
  if (!prev || !next) return 0;
  const cpu = next.cpu_stats?.cpu_usage?.total_usage - prev.cpu_stats?.cpu_usage?.total_usage;
  const sys = next.cpu_stats?.system_cpu_usage - prev.cpu_stats?.system_cpu_usage;
  const online = next.cpu_stats?.online_cpus || 1;
  if (!(cpu >= 0) || !(sys > 0)) return 0;
  return (cpu / sys) * online;
}

export function smooth(previous, sample, cfg = DEFAULTS) {
  if (previous === null || previous === undefined) return sample;
  const alpha = sample > previous ? cfg.riseAlpha : cfg.fallAlpha;
  return previous + alpha * (sample - previous);
}

const roundDown = (v, step) => Math.floor(v / step + 1e-9) * step;

/**
 * The next CPU budget. `state` carries the smoothed "others" and the last
 * applied budget; returns the new state and whether to apply.
 */
export function nextCpuBudget(input, state, cfg = DEFAULTS) {
  const othersRaw = Math.max(0, input.hostBusyCores - input.apiCores);
  const others = smooth(state.others, othersRaw, cfg);
  const available = input.hostCores - others - cfg.reserveCpus;
  const target = Math.min(cfg.maxCpus, Math.max(cfg.minCpus, roundDown(available, cfg.stepCpus)));
  const current = state.applied ?? cfg.maxCpus;
  let apply = false;
  if (target < current) apply = true;
  else if (target > current && input.now - (state.raisedAt ?? 0) >= cfg.raiseCooldownMs) apply = true;
  const applied = apply ? target : current;
  return {
    state: { others, applied, raisedAt: apply && target > current ? input.now : state.raisedAt ?? 0 },
    cpus: applied,
    apply,
    others,
    target,
  };
}

/**
 * Memory: the app may use up to maxMemoryMb while the host has room. Under
 * host memory pressure it may not grow past what it uses now (never below
 * minMemoryMb), and is told so, so its workers drop caches and idle ones go.
 */
export function nextMemoryBudget(input, state, cfg = DEFAULTS) {
  let pressure = state.pressure ?? false;
  const stalled = input.stalled === true;
  if (!pressure && (input.hostFreePct < cfg.pressureFreePct || stalled)) pressure = true;
  else if (pressure && input.hostFreePct > cfg.relievedFreePct && !stalled) pressure = false;
  const memoryMb = pressure
    ? Math.min(cfg.maxMemoryMb, Math.max(cfg.minMemoryMb, Math.round(input.apiMemoryMb || cfg.minMemoryMb)))
    : cfg.maxMemoryMb;
  return { state: { pressure }, memoryMb, memoryPressure: pressure };
}

/** MemTotal and MemAvailable from the text of /proc/meminfo, in kB (0 when absent). */
export function parseMeminfo(text) {
  const kb = (key) => Number(new RegExp(`^${key}:\\s+(\\d+)`, 'm').exec(String(text || ''))?.[1] || 0);
  return { totalKb: kb('MemTotal'), availableKb: kb('MemAvailable') };
}

/**
 * Linux's counterpart of macOS's kern.memorystatus_level: the share of memory,
 * 0-100, the kernel can hand out without swapping (MemAvailable counts free
 * memory plus the page cache it can reclaim, unlike MemFree).
 */
export function freeMemoryPct(meminfo) {
  if (!meminfo || !(meminfo.totalKb > 0)) return 100;
  return Math.max(0, Math.min(100, (meminfo.availableKb / meminfo.totalKb) * 100));
}

/**
 * The text of /proc/pressure/memory ("some avg10=1.23 avg60=... total=...",
 * then "full ..."), as percentages; null for a kernel without PSI.
 */
export function parsePressure(text) {
  const line = (kind) => {
    const m = new RegExp(`^${kind} avg10=([\\d.]+) avg60=([\\d.]+) avg300=([\\d.]+)`, 'm').exec(String(text || ''));
    return m ? { avg10: Number(m[1]), avg60: Number(m[2]), avg300: Number(m[3]) } : null;
  };
  const some = line('some');
  return some ? { some, full: line('full') } : null;
}

/** Whether tasks are stalling on memory, by PSI; never true without it. */
export function memoryStalled(pressure, cfg = DEFAULTS) {
  return Boolean(pressure && pressure.some.avg10 >= cfg.stallPct);
}

/**
 * The Docker API socket: DOCKER_SOCKET, then a unix:// DOCKER_HOST, then where
 * each platform keeps it -- Docker Desktop on macOS under ~/.docker/run (the
 * /var/run link is optional there), Docker Engine on Linux at /var/run, then
 * rootless Docker and Docker Desktop for Linux. `exists` is injected so this
 * stays pure.
 */
export function pickDockerSocket({ env = {}, platform, home = '', exists = () => false }) {
  if (env.DOCKER_SOCKET) return env.DOCKER_SOCKET;
  if (env.DOCKER_HOST && env.DOCKER_HOST.startsWith('unix://')) return env.DOCKER_HOST.slice('unix://'.length);
  const candidates =
    platform === 'darwin'
      ? [`${home}/.docker/run/docker.sock`, '/var/run/docker.sock']
      : [
          '/var/run/docker.sock',
          ...(env.XDG_RUNTIME_DIR ? [`${env.XDG_RUNTIME_DIR}/docker.sock`] : []),
          `${home}/.docker/desktop/docker.sock`,
        ];
  return candidates.find((c) => exists(c)) || '/var/run/docker.sock';
}
