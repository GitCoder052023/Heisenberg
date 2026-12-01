import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

/**
 * Browser sign-in. The browser proves itself once, with the token or a
 * one-time code from `hb dash login`, and gets an HttpOnly, SameSite=Strict
 * session cookie; no proxy in between ever holds the token. That matters on a
 * Mac running Docker Desktop, where any container can reach a dev server's
 * proxy: a proxy that added the token would lend it to every container.
 *
 * Sessions are stored as hashes (a stolen file signs nobody in), so a restart
 * of the server does not sign you out.
 */
const SESSION_TTL_MS = 14 * 86_400_000;
const CODE_TTL_MS = 120_000;

const hash = (v: string) => crypto.createHash('sha256').update(v, 'utf8').digest('hex');

export class Sessions {
  private file: string;
  private sessions = new Map<string, number>();
  private codes = new Map<string, number>();

  constructor(file: string) {
    this.file = file;
    try {
      const saved = JSON.parse(fs.readFileSync(file, 'utf8')) as Record<string, number>;
      for (const [h, exp] of Object.entries(saved)) if (exp > Date.now()) this.sessions.set(h, exp);
    } catch {
      /* none yet */
    }
  }

  private save(): void {
    fs.mkdirSync(path.dirname(this.file), { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(Object.fromEntries(this.sessions)), { mode: 0o600 });
    fs.renameSync(tmp, this.file);
  }

  create(): { id: string; maxAgeSeconds: number } {
    const id = crypto.randomBytes(32).toString('hex');
    this.sessions.set(hash(id), Date.now() + SESSION_TTL_MS);
    this.save();
    return { id, maxAgeSeconds: SESSION_TTL_MS / 1000 };
  }

  valid(id: string | undefined): boolean {
    if (!id || !/^[0-9a-f]{64}$/.test(id)) return false;
    const exp = this.sessions.get(hash(id));
    return exp !== undefined && exp > Date.now();
  }

  revoke(id: string | undefined): void {
    if (id && this.sessions.delete(hash(id))) this.save();
  }

  /** A one-time sign-in code, for opening the dashboard from a terminal. */
  mintCode(): string {
    const code = crypto.randomBytes(16).toString('hex');
    this.codes.set(hash(code), Date.now() + CODE_TTL_MS);
    return code;
  }

  redeem(code: string): boolean {
    const h = hash(code);
    const exp = this.codes.get(h);
    this.codes.delete(h);
    return exp !== undefined && exp > Date.now();
  }
}

export function cookieValue(header: string | undefined, name: string): string | undefined {
  for (const part of (header ?? '').split(';')) {
    const [k, ...v] = part.trim().split('=');
    if (k === name) return v.join('=');
  }
  return undefined;
}
