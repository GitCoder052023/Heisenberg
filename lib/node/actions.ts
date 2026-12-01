import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import type { ActionLine, ActionParams, ActionRecord, ActionType } from './types.ts';
import { childEnv, SHA, TAG } from './exec.ts';
import { hbArgs, type Settings } from './hb.ts';

/**
 * Everything the dashboard and the MCP server can DO is in this table, and
 * each entry is an hb command (or gh, for re-running and cancelling CI) with
 * its arguments validated here. There is no free-form command and no deploy
 * logic of its own: hb deploy and hb rollback carry every gate and lock.
 *
 * Neither can build `hb deploy --skip-ci-gate`. Waiving the CI gate is a
 * decision for a person at a terminal, not a button or a tool call.
 */

export class ActionError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

interface Step {
  cmd: string;
  args: string[];
}

interface ActionDef {
  label: (p: ActionParams) => string;
  steps: (p: ActionParams, s: Settings) => Step[];
  /** Holds the host: only one of these at a time. */
  exclusive: boolean;
  /** Safe to stop part-way. Never a deploy or rollback: production could be left between colours. */
  interruptible: boolean;
  /** Changes production or CI, rather than only reading. */
  changes: boolean;
  summary: string;
}

const hb = (s: Settings, ...args: string[]): Step => ({ cmd: s.bin, args: hbArgs(s, ...args) });

function requireSha(p: ActionParams): string {
  if (!p.sha || !SHA.test(p.sha)) throw new ActionError(400, 'a commit SHA (7-40 hex characters) is required');
  return p.sha;
}

function requireRun(p: ActionParams): string {
  if (!Number.isSafeInteger(p.runId) || (p.runId ?? 0) <= 0) throw new ActionError(400, 'a workflow run id is required');
  return String(p.runId);
}

function requireGitHub(s: Settings): string {
  if (!/^[\w.-]+\/[\w.-]+$/.test(s.githubRepo)) throw new ActionError(400, 'no GitHub repository is configured (source.githubRepo)');
  return s.githubRepo;
}

export const ACTIONS: Record<ActionType, ActionDef> = {
  deploy: {
    summary: 'Ship a commit through every gate (CI, health, warm-up, smoke, soak); rolls itself back on failure.',
    label: (p) => `Deploy ${(p.sha ?? '').slice(0, 7)}${p.force ? ' (--force)' : ''}`,
    steps: (p, s) => [hb(s, 'deploy', requireSha(p), ...(p.force ? ['--force'] : []))],
    exclusive: true,
    interruptible: false,
    changes: true,
  },
  rollback: {
    summary: 'Put the previous release (or the given image tag) back live, without a rebuild.',
    label: (p) => (p.tag ? `Roll back to ${p.tag}` : 'Roll back to the previous release'),
    steps: (p, s) => {
      if (p.tag !== undefined && !TAG.test(p.tag)) throw new ActionError(400, 'a rollback target is a 12-character image tag');
      return [hb(s, 'rollback', ...(p.tag ? [p.tag] : []))];
    },
    exclusive: true,
    interruptible: false,
    changes: true,
  },
  'autodeploy-pause': {
    summary: 'Stop the watcher deploying pushes (deploys by hand still work).',
    label: () => 'Pause auto-deploy',
    steps: (_p, s) => [hb(s, 'watch', 'pause')],
    exclusive: false,
    interruptible: false,
    changes: true,
  },
  'autodeploy-resume': {
    summary: 'Let the watcher deploy pushes again.',
    label: () => 'Resume auto-deploy',
    steps: (_p, s) => [hb(s, 'watch', 'resume')],
    exclusive: false,
    interruptible: false,
    changes: true,
  },
  offline: {
    summary: 'Planned downtime: stop the tunnel so the domain no longer reaches this Mac (hb pause).',
    label: () => 'Take the backend offline',
    steps: (_p, s) => [hb(s, 'pause')],
    exclusive: true,
    interruptible: false,
    changes: true,
  },
  online: {
    summary: 'End planned downtime: start the tunnel again (hb resume).',
    label: () => 'Bring the backend back online',
    steps: (_p, s) => [hb(s, 'resume')],
    exclusive: true,
    interruptible: false,
    changes: true,
  },
  'runners-up': {
    summary: 'Start the self-hosted CI runners now.',
    label: () => 'Start the CI runners',
    steps: (_p, s) => [hb(s, 'runners', 'up')],
    exclusive: true,
    interruptible: false,
    changes: true,
  },
  'runners-down': {
    summary: 'Stop the self-hosted CI runners now.',
    label: () => 'Stop the CI runners',
    steps: (_p, s) => [hb(s, 'runners', 'down')],
    exclusive: true,
    interruptible: false,
    changes: true,
  },
  'runners-status': {
    summary: 'The runners as hb runners status reports them.',
    label: () => 'CI runner status',
    steps: (_p, s) => [hb(s, 'runners', 'status')],
    exclusive: false,
    interruptible: true,
    changes: false,
  },
  'run-rerun-failed': {
    summary: 'Re-run the failed jobs of a GitHub Actions run.',
    label: (p) => `Re-run failed jobs of run ${p.runId}`,
    steps: (p, s) => [{ cmd: 'gh', args: ['run', 'rerun', requireRun(p), '--failed', '-R', requireGitHub(s)] }],
    exclusive: false,
    interruptible: false,
    changes: true,
  },
  'run-cancel': {
    summary: 'Cancel a GitHub Actions run.',
    label: (p) => `Cancel run ${p.runId}`,
    steps: (p, s) => [{ cmd: 'gh', args: ['run', 'cancel', requireRun(p), '-R', requireGitHub(s)] }],
    exclusive: false,
    interruptible: false,
    changes: true,
  },
  verify: {
    summary: 'Check the whole path, from the internet to the app (hb verify).',
    label: (p) => `Verify${p.local ? ' (this Mac only)' : ''}`,
    steps: (p, s) => [hb(s, 'verify', ...(p.local ? ['--local'] : []))],
    exclusive: false,
    interruptible: true,
    changes: false,
  },
  status: {
    summary: 'What is live, whether it is healthy and whether it matches git (hb status --public).',
    label: () => 'Production status',
    steps: (_p, s) => [hb(s, 'status', '--public')],
    exclusive: false,
    interruptible: true,
    changes: false,
  },
  doctor: {
    summary: 'Check this Mac is ready to host the backend (hb doctor).',
    label: () => 'Doctor',
    steps: (_p, s) => [hb(s, 'doctor')],
    exclusive: false,
    interruptible: true,
    changes: false,
  },
};

/** Only the parameters each action understands survive; everything else is dropped. */
export function cleanParams(type: ActionType, raw: Record<string, unknown>): ActionParams {
  const p: ActionParams = {};
  if (type === 'deploy' && typeof raw.sha === 'string') p.sha = raw.sha.trim().toLowerCase();
  if (type === 'deploy' && raw.force === true) p.force = true;
  if (type === 'rollback' && typeof raw.tag === 'string' && raw.tag.trim()) p.tag = raw.tag.trim().toLowerCase();
  if ((type === 'run-rerun-failed' || type === 'run-cancel') && typeof raw.runId === 'number') p.runId = raw.runId;
  if (type === 'verify' && raw.local === true) p.local = true;
  return p;
}

const RUNNER_SCRIPT = path.join(path.dirname(fileURLToPath(import.meta.url)), 'action-runner.mjs');

function alive(pid: number | null): boolean {
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException).code === 'EPERM';
  }
}

/**
 * Actions, stored under <paths.root>/actions: one JSON record and one log per
 * action, shared by the dashboard and the MCP server, so either one sees what
 * the other started.
 */
export class ActionStore {
  readonly dir: string;
  private s: Settings;

  constructor(settings: Settings) {
    this.s = settings;
    // Made by the first action, so reading never creates anything on disk.
    this.dir = path.join(settings.root, 'actions');
  }

  private metaPath = (id: string) => path.join(this.dir, `${id}.json`);
  private logPath = (id: string) => path.join(this.dir, `${id}.log`);

  get(id: string): ActionRecord | null {
    if (!/^[\w-]+$/.test(id)) return null;
    let rec: ActionRecord;
    try {
      rec = JSON.parse(fs.readFileSync(this.metaPath(id), 'utf8'));
    } catch {
      return null;
    }
    // A runner that died without recording an exit (the Mac rebooted, say).
    if (rec.status === 'running' && rec.pid && !alive(rec.pid)) rec.status = 'lost';
    return rec;
  }

  list(limit = 100): ActionRecord[] {
    if (!fs.existsSync(this.dir)) return [];
    return fs
      .readdirSync(this.dir)
      .filter((f) => f.endsWith('.json') && !f.endsWith('.spec.json'))
      .sort()
      .reverse()
      .slice(0, limit)
      .map((f) => this.get(f.slice(0, -5)))
      .filter((r): r is ActionRecord => r !== null);
  }

  running(): ActionRecord[] {
    return this.list(30).filter((r) => r.status === 'running');
  }

  lines(id: string, fromByte = 0): { lines: ActionLine[]; nextByte: number } {
    let fd: number;
    try {
      fd = fs.openSync(this.logPath(id), 'r');
    } catch {
      return { lines: [], nextByte: fromByte };
    }
    try {
      const size = fs.fstatSync(fd).size;
      if (size <= fromByte) return { lines: [], nextByte: fromByte };
      const buf = Buffer.alloc(size - fromByte);
      fs.readSync(fd, buf, 0, buf.length, fromByte);
      const text = buf.toString('utf8');
      const end = text.lastIndexOf('\n');
      if (end < 0) return { lines: [], nextByte: fromByte };
      const lines = text
        .slice(0, end)
        .split('\n')
        .map((l) => {
          const tab = l.indexOf('\t');
          return { t: Number(l.slice(0, tab)), text: l.slice(tab + 1) };
        });
      return { lines, nextByte: fromByte + Buffer.byteLength(text.slice(0, end + 1)) };
    } finally {
      fs.closeSync(fd);
    }
  }

  start(type: string, rawParams: Record<string, unknown>, origin: ActionRecord['origin']): ActionRecord {
    if (!Object.hasOwn(ACTIONS, type)) throw new ActionError(400, `unknown action "${type}"`);
    const def = ACTIONS[type as ActionType];
    const params = cleanParams(type as ActionType, rawParams);
    const steps = def.steps(params, this.s);

    if (def.exclusive) {
      const busy = this.running().find((r) => ACTIONS[r.type]?.exclusive);
      if (busy) throw new ActionError(409, `"${busy.label}" is still running; wait for it to finish first.`);
    }

    fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
    const stamp = new Date().toISOString().replace(/[-:]/g, '').replace(/\.\d+Z$/, 'Z');
    const id = `${stamp}-${type}-${crypto.randomBytes(3).toString('hex')}`;
    const record: ActionRecord = {
      id,
      type: type as ActionType,
      label: def.label(params),
      params,
      commands: steps.map((st) => [st.cmd === this.s.bin ? 'hb' : st.cmd, ...st.args.filter((a, i, all) => !(st.cmd === this.s.bin && (a === '--config' || all[i - 1] === '--config')))].join(' ')),
      status: 'running',
      exitCode: null,
      startedAt: new Date().toISOString(),
      endedAt: null,
      pid: null,
      interruptible: def.interruptible,
      origin,
      sha: params.sha ?? null,
    };
    fs.writeFileSync(this.metaPath(id), JSON.stringify(record, null, 2), { mode: 0o600 });
    fs.writeFileSync(this.logPath(id), '', { mode: 0o600 });

    const specPath = path.join(this.dir, `${id}.spec.json`);
    const cwd = path.dirname(this.s.configFile);
    fs.writeFileSync(
      specPath,
      JSON.stringify({ metaFile: this.metaPath(id), logFile: this.logPath(id), env: childEnv(), steps: steps.map((st) => ({ ...st, cwd })) }),
      { mode: 0o600 }
    );

    const child = spawn(process.execPath, [RUNNER_SCRIPT, specPath], { detached: true, stdio: 'ignore', env: childEnv(), cwd });
    child.unref();
    return record;
  }

  interrupt(id: string): ActionRecord {
    const rec = this.get(id);
    if (!rec) throw new ActionError(404, 'no such action');
    if (rec.status !== 'running' || !rec.pid) throw new ActionError(409, 'that action is not running');
    if (!rec.interruptible) {
      throw new ActionError(409, `${rec.label} cannot be interrupted: stopping it part-way could leave production between colours.`);
    }
    process.kill(rec.pid, 'SIGINT');
    return rec;
  }

  /** Waits until the action ends or `timeoutMs` passes; returns the record either way. */
  async wait(id: string, timeoutMs: number): Promise<ActionRecord | null> {
    const until = Date.now() + timeoutMs;
    for (;;) {
      const rec = this.get(id);
      if (!rec || rec.status !== 'running' || Date.now() >= until) return rec;
      await new Promise((r) => setTimeout(r, 500));
    }
  }
}
