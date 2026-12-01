import { execFile } from 'node:child_process';
import os from 'node:os';

/**
 * Every child process -- read-only probes and hb's own commands alike -- gets
 * this environment and nothing from the server's own. hb finds its settings in
 * the manifest; the dashboard's token has no business in a child's environment.
 */
export function childEnv(extra: Record<string, string> = {}): NodeJS.ProcessEnv {
  return {
    PATH: ['/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/bin', '/usr/sbin', '/sbin'].join(':'),
    HOME: os.homedir(),
    USER: os.userInfo().username,
    LANG: process.env.LANG || 'en_US.UTF-8',
    TERM: 'dumb',
    HB_NO_COLOR: '1',
    ...extra,
  };
}

export interface ExecResult {
  ok: boolean;
  code: number | null;
  stdout: string;
  stderr: string;
}

export function run(cmd: string, args: string[], opts: { timeoutMs?: number; cwd?: string; maxBuffer?: number } = {}): Promise<ExecResult> {
  return new Promise((resolve) => {
    execFile(
      cmd,
      args,
      {
        env: childEnv(),
        cwd: opts.cwd,
        timeout: opts.timeoutMs ?? 20_000,
        maxBuffer: opts.maxBuffer ?? 32 * 1024 * 1024,
        encoding: 'utf8',
      },
      (err, stdout, stderr) => {
        const raw = err ? (err as { code?: unknown }).code : 0;
        const code = typeof raw === 'number' ? raw : null;
        resolve({ ok: !err, code, stdout: stdout ?? '', stderr: stderr ?? '' });
      }
    );
  });
}

/** A small TTL cache, so a page refresh does not cost a round of gh and docker calls. */
export class TtlCache {
  private entries = new Map<string, { at: number; ttl: number; value: Promise<unknown> }>();

  get<T>(key: string, ttlMs: number, load: () => Promise<T>): Promise<T> {
    const hit = this.entries.get(key);
    if (hit && Date.now() - hit.at < hit.ttl) return hit.value as Promise<T>;
    const value = load().catch((err) => {
      this.entries.delete(key);
      throw err;
    });
    this.entries.set(key, { at: Date.now(), ttl: ttlMs, value });
    return value;
  }

  /** Keep a settled value longer (a finished job's log never changes). */
  extend(key: string, ttlMs: number): void {
    const hit = this.entries.get(key);
    if (hit) hit.ttl = ttlMs;
  }

  clear(prefix = ''): void {
    for (const key of this.entries.keys()) if (key.startsWith(prefix)) this.entries.delete(key);
  }
}

// eslint-disable-next-line no-control-regex -- ANSI escapes are what this strips
export const stripAnsi = (s: string): string => s.replace(/\x1b\[[0-9;]*[A-Za-z]/g, '');

export const SHA = /^[0-9a-f]{7,40}$/;
export const TAG = /^[0-9a-f]{12}$/;

/**
 * Masks values that look like credentials, as hb_redact does (lib/incident.sh):
 * bearer tokens, JWTs, common API key shapes, URL passwords, and KEY=value
 * pairs whose key names a secret. For settings shown to people or agents.
 */
export function redact(text: string): string {
  return text
    .replace(/([Bb]earer )[A-Za-z0-9._~+/=-]{8,}/g, '$1[redacted]')
    .replace(/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}/g, '[redacted-jwt]')
    .replace(/(sk|pk|rk)_(live|test)_[A-Za-z0-9]{6,}/g, '[redacted-key]')
    .replace(/(:\/\/[^:/@\s]+):[^@/\s]+@/g, '$1:[redacted]@')
    .replace(/([A-Za-z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY)[A-Za-z0-9_]*[=:]\s*)[^\s,"]+/gi, '$1[redacted]');
}
