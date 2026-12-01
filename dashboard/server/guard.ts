import crypto from 'node:crypto';
import type { IncomingMessage } from 'node:http';

const LOOPBACK = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);
const SAFE_METHODS = new Set(['GET', 'HEAD']);
const ALLOWED_FETCH_SITES = new Set(['same-origin', 'none']);

export const TOKEN_HEADER = 'x-hb-dash-token';

const sha256 = (value: string): Buffer => crypto.createHash('sha256').update(value, 'utf8').digest();

/** Constant-time comparison that leaks neither content nor length. */
export function tokensMatch(presented: string, expected: string): boolean {
  return crypto.timingSafeEqual(sha256(presented), sha256(expected));
}

export interface GuardOptions {
  port: number;
  token: string;
  allowedOrigins: string[];
  hostNames: string[];
  /** A signed-in browser; scripts send the token header instead. */
  hasSession: (req: IncomingMessage) => boolean;
}

export type Refusal = { status: number; reason: string } | null;

/**
 * The locks in front of a server that can deploy and roll back production:
 *
 * - loopback only: nothing on the network can reach it;
 * - the Host must name this server, which defeats DNS rebinding;
 * - no cross-site browser request and no foreign Origin, so a page you have
 *   open elsewhere cannot drive it;
 * - the token, or a session from signing in with it;
 * - changes must be JSON, which a browser cannot send cross-origin without a
 *   preflight this server never answers.
 *
 * `anonymous` (signing in, and the UI's static files, which hold no data)
 * skips only the token/session check.
 */
export function createGuard(opts: GuardOptions) {
  const hosts = new Set(opts.hostNames.map((h) => `${h}:${opts.port}`));
  const origins = new Set(opts.allowedOrigins);

  return (req: IncomingMessage, anonymous = false): Refusal => {
    if (!LOOPBACK.has(req.socket.remoteAddress || '')) return { status: 403, reason: 'the dashboard is only reachable from this Mac' };
    if (!hosts.has((req.headers.host || '').toLowerCase())) return { status: 403, reason: 'unexpected Host header' };
    const site = req.headers['sec-fetch-site'];
    if (typeof site === 'string' && !ALLOWED_FETCH_SITES.has(site.toLowerCase())) return { status: 403, reason: 'cross-site requests are not allowed' };
    const origin = req.headers.origin;
    if (origin !== undefined && !origins.has(origin)) return { status: 403, reason: 'origin not allowed' };
    const presented = req.headers[TOKEN_HEADER];
    if (presented !== undefined && (typeof presented !== 'string' || !tokensMatch(presented, opts.token))) {
      return { status: 403, reason: 'dashboard token invalid' };
    }
    if (!anonymous && presented === undefined && !opts.hasSession(req)) return { status: 401, reason: 'sign in to the dashboard' };
    if (!SAFE_METHODS.has(req.method || 'GET') && !(req.headers['content-type'] || '').startsWith('application/json')) {
      return { status: 415, reason: 'changes must be application/json' };
    }
    return null;
  };
}
