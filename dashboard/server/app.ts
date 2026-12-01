import fs from 'node:fs';
import http, { type IncomingMessage, type ServerResponse } from 'node:http';
import path from 'node:path';
import { ACTIONS, ActionError, Hb, readIncident, type ActionType } from '../../lib/node/index.ts';
import { APP_HOST, type DashConfig } from './config.ts';
import { createGuard, TOKEN_HEADER, tokensMatch } from './guard.ts';
import { cookieValue, Sessions } from './sessions.ts';

class HttpError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

const SECURITY_HEADERS: Record<string, string> = {
  'x-content-type-options': 'nosniff',
  'x-frame-options': 'DENY',
  'referrer-policy': 'no-referrer',
  'cross-origin-opener-policy': 'same-origin',
  'cross-origin-resource-policy': 'same-origin',
};

const CSP = [
  "default-src 'self'",
  "script-src 'self'",
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' data:",
  "font-src 'self' data:",
  "connect-src 'self'",
  "frame-ancestors 'none'",
  "base-uri 'none'",
  "form-action 'self'",
].join('; ');

const TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.json': 'application/json',
  '.txt': 'text/plain; charset=utf-8',
};

function send(res: ServerResponse, status: number, body: unknown): void {
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store', ...SECURITY_HEADERS });
  res.end(JSON.stringify(body));
}

async function readJson(req: IncomingMessage): Promise<Record<string, unknown>> {
  let size = 0;
  const chunks: Buffer[] = [];
  for await (const chunk of req) {
    size += (chunk as Buffer).length;
    if (size > 64 * 1024) throw new HttpError(413, 'request body too large');
    chunks.push(chunk as Buffer);
  }
  try {
    const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error();
    return parsed as Record<string, unknown>;
  } catch {
    throw new HttpError(400, 'body must be a JSON object');
  }
}

/** The built UI. Only files that resolve inside dist/ are served; anything else gets index.html. */
function serveStatic(cfg: DashConfig, url: URL, res: ServerResponse): void {
  const index = path.join(cfg.distDir, 'index.html');
  if (!fs.existsSync(index)) {
    res.writeHead(503, { 'content-type': 'text/plain; charset=utf-8', ...SECURITY_HEADERS });
    res.end('The dashboard UI is not built. In the Heisenberg checkout: npm --prefix dashboard ci && npm --prefix dashboard run build\n');
    return;
  }
  let file = index;
  try {
    const wanted = path.resolve(cfg.distDir, `.${decodeURIComponent(url.pathname)}`);
    if (wanted.startsWith(cfg.distDir + path.sep) && fs.statSync(wanted).isFile()) file = wanted;
  } catch {
    /* not a file: the single-page app handles the route */
  }
  const isAsset = file !== index && file.includes(`${path.sep}assets${path.sep}`);
  res.writeHead(200, {
    'content-type': TYPES[path.extname(file)] ?? 'application/octet-stream',
    'cache-control': isAsset ? 'public, max-age=31536000, immutable' : 'no-store',
    'content-security-policy': CSP,
    ...SECURITY_HEADERS,
  });
  fs.createReadStream(file).pipe(res);
}

type Handler = (req: IncomingMessage, res: ServerResponse, m: RegExpExecArray, url: URL) => Promise<unknown> | unknown;

export function createApp(hb: Hb, cfg: DashConfig): http.Server {
  const s = hb.settings;
  const sessions = new Sessions(path.join(cfg.dataDir, 'sessions.json'));
  const sessionOf = (req: IncomingMessage) => cookieValue(req.headers.cookie, cfg.cookie);
  const guard = createGuard({
    port: cfg.port,
    token: cfg.token,
    allowedOrigins: cfg.allowedOrigins,
    hostNames: [APP_HOST, '127.0.0.1', 'localhost'],
    hasSession: (req) => sessions.valid(sessionOf(req)),
  });

  // Signing in is the one thing an unauthenticated request may do, so failures
  // are counted and a burst of them is turned away. A token or a code is 128
  // bits or more; this is about noise, not guessing.
  let failures: number[] = [];
  function signIn(req: IncomingMessage, res: ServerResponse, body: Record<string, unknown>) {
    failures = failures.filter((t) => Date.now() - t < 60_000);
    if (failures.length >= 20) throw new HttpError(429, 'too many failed sign-ins; wait a minute');
    const ok =
      (typeof body.token === 'string' && tokensMatch(body.token.trim(), cfg.token)) ||
      (typeof body.code === 'string' && /^[0-9a-f]{32}$/.test(body.code) && sessions.redeem(body.code));
    if (!ok) {
      failures.push(Date.now());
      console.warn('[hb dash] failed sign-in');
      throw new HttpError(401, 'That token or code is not valid (codes work once, for two minutes).');
    }
    const session = sessions.create();
    res.setHeader('set-cookie', `${cfg.cookie}=${session.id}; HttpOnly; SameSite=Strict; Path=/; Max-Age=${session.maxAgeSeconds}`);
    console.log(`[hb dash] signed in (${req.headers['user-agent']?.slice(0, 60) ?? 'unknown client'})`);
    return { authenticated: true };
  }

  function stream(req: IncomingMessage, res: ServerResponse, id: string): void {
    if (!hb.actions.get(id)) throw new HttpError(404, 'no such action');
    res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', connection: 'keep-alive', ...SECURITY_HEADERS });
    let offset = 0;
    let beat = Date.now();
    const tick = () => {
      const { lines, nextByte } = hb.actions.lines(id, offset);
      offset = nextByte;
      if (lines.length) {
        res.write(`event: lines\ndata: ${JSON.stringify(lines)}\n\n`);
        beat = Date.now();
      }
      const rec = hb.actions.get(id);
      if (!rec || (rec.status !== 'running' && !lines.length)) {
        res.write(`event: end\ndata: ${JSON.stringify(rec)}\n\n`);
        hb.invalidate();
        clearInterval(timer);
        res.end();
        return;
      }
      if (Date.now() - beat > 15_000) {
        res.write(': keep-alive\n\n');
        beat = Date.now();
      }
    };
    const timer = setInterval(tick, 400);
    tick();
    req.on('close', () => clearInterval(timer));
  }

  const ANONYMOUS = true;
  const routes: [string, RegExp, Handler, boolean?][] = [
    ['GET', /^\/api\/session$/, (req) => ({ authenticated: sessions.valid(sessionOf(req)) || req.headers[TOKEN_HEADER] !== undefined, app: s.app }), ANONYMOUS],
    ['POST', /^\/api\/session$/, async (req, res) => signIn(req, res, await readJson(req)), ANONYMOUS],
    [
      'DELETE',
      /^\/api\/session$/,
      (req, res) => {
        sessions.revoke(sessionOf(req));
        res.setHeader('set-cookie', `${cfg.cookie}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0`);
        return { authenticated: false };
      },
    ],
    [
      'POST',
      /^\/api\/login-codes$/,
      (req) => {
        // From a terminal only: minting a code takes the token itself, not a session.
        if (req.headers[TOKEN_HEADER] === undefined) throw new HttpError(403, 'minting a sign-in code needs the token');
        const code = sessions.mintCode();
        return { code, url: `http://${APP_HOST}:${cfg.port}/login?code=${code}` };
      },
    ],
    ['GET', /^\/api\/overview$/, () => hb.overview()],
    ['GET', /^\/api\/deployments$/, () => hb.deployments.list()],
    [
      'GET',
      /^\/api\/deployments\/([0-9a-f]{7,40})$/,
      (_q, _s, m, url) => hb.deployments.detail(m[1], Number(url.searchParams.get('run')) || undefined, Number(url.searchParams.get('attempt')) || undefined),
    ],
    ['GET', /^\/api\/jobs\/(\d+)\/log$/, (_q, _s, m) => hb.deployments.jobLog(Number(m[1]))],
    ['GET', /^\/api\/production$/, () => hb.production.snapshot()],
    [
      'GET',
      /^\/api\/incidents\/([\w.-]+\.md)$/,
      (_q, _s, m) => {
        const text = readIncident(s.state, m[1]);
        if (text === null) throw new HttpError(404, 'no such incident');
        return { file: m[1], text };
      },
    ],
    ['GET', /^\/api\/runners$/, () => hb.runners()],
    [
      'GET',
      /^\/api\/action-types$/,
      () =>
        (Object.keys(ACTIONS) as ActionType[]).map((type) => {
          const d = ACTIONS[type];
          return { type, label: d.label({}), summary: d.summary, changes: d.changes, exclusive: d.exclusive, interruptible: d.interruptible };
        }),
    ],
    ['GET', /^\/api\/actions$/, () => hb.actions.list()],
    [
      'GET',
      /^\/api\/actions\/([\w-]+)$/,
      (_q, _s, m) => {
        const action = hb.actions.get(m[1]);
        if (!action) throw new HttpError(404, 'no such action');
        return { action, lines: hb.actions.lines(m[1]).lines, deploy: hb.deployments.actionRecord(action) };
      },
    ],
    [
      'GET',
      /^\/api\/actions\/([\w-]+)\/stream$/,
      (req, res, m) => {
        stream(req, res, m[1]);
        return undefined;
      },
    ],
    [
      'POST',
      /^\/api\/actions$/,
      async (req) => {
        const body = await readJson(req);
        const params = body.params && typeof body.params === 'object' && !Array.isArray(body.params) ? (body.params as Record<string, unknown>) : {};
        const rec = hb.actions.start(String(body.type ?? ''), params, 'dashboard');
        hb.invalidate();
        console.log(`[hb dash] action ${rec.id}: ${rec.commands.join(' && ')}`);
        return rec;
      },
    ],
    ['POST', /^\/api\/actions\/([\w-]+)\/interrupt$/, (_q, _s, m) => hb.actions.interrupt(m[1])],
  ];

  return http.createServer(async (req, res) => {
    const url = new URL(req.url || '/', `http://127.0.0.1:${cfg.port}`);
    const isApi = url.pathname.startsWith('/api/');
    const route = isApi ? routes.find(([method, pattern]) => method === req.method && pattern.test(url.pathname)) : undefined;
    const refusal = guard(req, !isApi || route?.[3] === ANONYMOUS);
    if (refusal) {
      if (refusal.status !== 401) console.warn(`[hb dash] refused ${req.method} ${url.pathname}: ${refusal.reason}`);
      return send(res, refusal.status, { error: refusal.reason });
    }
    if (!isApi) {
      if (req.method !== 'GET' && req.method !== 'HEAD') return send(res, 405, { error: 'method not allowed' });
      // The session cookie lives on hb.localhost alone, so the UI is opened there.
      if ((req.headers.host || '').toLowerCase() !== `${APP_HOST}:${cfg.port}`) {
        res.writeHead(307, { location: `http://${APP_HOST}:${cfg.port}${url.pathname}${url.search}`, ...SECURITY_HEADERS });
        return res.end();
      }
      return serveStatic(cfg, url, res);
    }
    if (!route) return send(res, 404, { error: 'not found' });
    const [, pattern, handler] = route;
    try {
      const out = await handler(req, res, pattern.exec(url.pathname)!, url);
      if (!res.headersSent) send(res, 200, out);
    } catch (err) {
      const status = err instanceof HttpError || err instanceof ActionError ? err.status : 502;
      if (status >= 500) console.error(`[hb dash] ${req.method} ${url.pathname}:`, err);
      if (!res.headersSent) send(res, status, { error: (err as Error).message });
    }
  });
}
