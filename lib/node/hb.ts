import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { redact, run } from './exec.ts';

/**
 * hb's settings, as `hb config --json` resolves them: the manifest, the
 * environment and the defaults combined by the same code every hb command
 * uses. The Node layer never reads heisenberg.json itself, so it cannot
 * disagree with the CLI about a setting.
 */

const here = path.dirname(fileURLToPath(import.meta.url));
/** lib/node -> the Heisenberg checkout. */
export const HB_HOME = path.resolve(here, '..', '..');
export const HB_BIN = path.join(HB_HOME, 'bin', 'hb');

export interface Settings {
  home: string;
  bin: string;
  version: string;
  configFile: string;
  app: string;
  domain: string;
  root: string;
  state: string;
  logDir: string;
  repo: string;
  branch: string;
  githubRepo: string;
  ciRequired: boolean;
  ciCheck: string;
  imageName: string;
  composeProject: string;
  adminPort: number;
  dashPort: number;
  readyPath: string;
  healthPath: string;
  agentPrefix: string;
  docker: string;
  runners: {
    enabled: boolean;
    count: number;
    name: string;
    containerPrefix: string;
    minFreeGb: number;
    macosEnabled: boolean;
    macosDir: string;
  };
  /** Every HB_* setting as hb resolved it. */
  raw: Record<string, string>;
}

export class SettingsError extends Error {}

export function settingsFrom(raw: Record<string, string>): Settings {
  const s = (k: string) => raw[k] ?? '';
  const n = (k: string) => Number(raw[k] ?? NaN);
  if (!s('HB_APP_NAME')) throw new SettingsError('hb reported no app name; is the manifest valid? (hb config --check)');
  return {
    home: s('HB_HOME') || HB_HOME,
    bin: path.join(s('HB_HOME') || HB_HOME, 'bin', 'hb'),
    version: s('HB_VERSION'),
    configFile: s('HB_CONFIG_FILE'),
    app: s('HB_APP_NAME'),
    domain: s('HB_SERVER_NAME'),
    root: s('HB_ROOT'),
    state: s('HB_STATE'),
    logDir: s('HB_LOG_DIR'),
    repo: s('HB_REPO'),
    branch: s('HB_BRANCH'),
    githubRepo: s('HB_GITHUB_REPO'),
    ciRequired: s('HB_CI_GATE') === 'required',
    ciCheck: s('HB_CI_CHECK_NAME'),
    imageName: s('HB_IMAGE_NAME'),
    composeProject: s('HB_COMPOSE_PROJECT'),
    adminPort: n('HB_ADMIN_PORT'),
    dashPort: n('HB_DASH_PORT'),
    readyPath: s('HB_READY_PATH'),
    healthPath: s('HB_HEALTH_PATH'),
    agentPrefix: s('HB_AGENT_PREFIX'),
    docker: s('HB_DOCKER_BIN') || 'docker',
    runners: {
      enabled: s('HB_RUNNERS') === 'on',
      count: n('HB_RUNNERS_COUNT'),
      name: s('HB_RUNNERS_NAME'),
      containerPrefix: `hb-${s('HB_APP_NAME')}-runner`,
      minFreeGb: n('HB_RUNNERS_MIN_FREE_GB'),
      macosEnabled: s('HB_RUNNERS_MACOS') === 'on',
      macosDir: s('HB_RUNNERS_MACOS_DIR'),
    },
    raw,
  };
}

/**
 * Loads the settings for one manifest. `configFile` empty means hb's own
 * lookup ($HB_CONFIG, then ./heisenberg.json in `cwd`).
 */
export async function loadSettings(configFile = '', cwd = process.cwd()): Promise<Settings> {
  if (!fs.existsSync(HB_BIN)) throw new SettingsError(`hb not found at ${HB_BIN}`);
  const args = [...(configFile ? ['--config', configFile] : []), 'config', '--json'];
  const res = await run(HB_BIN, args, { cwd, timeoutMs: 20_000 });
  if (!res.ok) {
    const why = (res.stderr || res.stdout).trim().split('\n').filter(Boolean).slice(-6).join('\n');
    throw new SettingsError(`hb config --json failed:\n${why}`);
  }
  let raw: Record<string, string>;
  try {
    raw = JSON.parse(res.stdout);
  } catch {
    throw new SettingsError('hb config --json did not print JSON');
  }
  if (!raw.HB_CONFIG_FILE) throw new SettingsError('no heisenberg.json found; pass --config or run from the app repository');
  return settingsFrom(raw);
}

/** The arguments that run an hb command against the same manifest. */
export function hbArgs(s: Settings, ...args: string[]): string[] {
  return ['--config', s.configFile, ...args];
}

/** Every setting with anything that looks like a credential masked (a smoke command's auth header, say). */
export function publicSettings(s: Settings): Record<string, string> {
  return Object.fromEntries(Object.entries(s.raw).map(([k, v]) => [k, redact(v)]));
}
