// node --test tests/node/
//
// The dashboard server's locks, sign-in and static files, on a real HTTP
// server bound to the loopback on a spare port, with no app deployed.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import type { AddressInfo } from 'node:net';
import { Hb } from '../../lib/node/index.ts';
import { settingsFrom } from '../../lib/node/hb.ts';
import { buildConfig, readToken, DashConfigError } from '../../dashboard/server/config.ts';
import { createApp } from '../../dashboard/server/app.ts';

const TOKEN = 'a'.repeat(64);
let root: string;
let server: http.Server;
let port: number;

function request(p: string, init: { method?: string; headers?: Record<string, string>; body?: string; host?: string } = {}) {
  return new Promise<{ status: number; headers: http.IncomingHttpHeaders; body: string }>((resolve, reject) => {
    const req = http.request(
      { host: '127.0.0.1', port, path: p, method: init.method ?? 'GET', headers: { host: init.host ?? `hb.localhost:${port}`, ...init.headers } },
      (res) => {
        let body = '';
        res.setEncoding('utf8');
        res.on('data', (c) => (body += c));
        res.on('end', () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body }));
      }
    );
    req.on('error', reject);
    req.end(init.body);
  });
}

before(async () => {
  root = fs.mkdtempSync(path.join(os.tmpdir(), 'hb-dash-'));
  fs.writeFileSync(path.join(root, 'dash.env'), `HB_DASH_TOKEN=${TOKEN}\n`, { mode: 0o600 });
  const home = path.join(root, 'hb-home');
  fs.mkdirSync(path.join(home, 'dashboard', 'dist', 'assets'), { recursive: true });
  fs.writeFileSync(path.join(home, 'dashboard', 'dist', 'index.html'), '<!doctype html><title>hb</title>');
  fs.writeFileSync(path.join(home, 'dashboard', 'dist', 'assets', 'app.js'), 'console.log(1)');
  fs.writeFileSync(path.join(root, 'outside.txt'), 'secret');

  // Bind first to learn a free port, then build the config for it.
  const probe = http.createServer();
  await new Promise<void>((r) => probe.listen(0, '127.0.0.1', () => r()));
  port = (probe.address() as AddressInfo).port;
  await new Promise<void>((r) => probe.close(() => r()));

  const s = settingsFrom({
    HB_HOME: home,
    HB_CONFIG_FILE: path.join(root, 'app', 'heisenberg.json'),
    HB_APP_NAME: 'shop',
    HB_ROOT: root,
    HB_STATE: path.join(root, 'state'),
    HB_DASH_PORT: String(port),
    HB_ADMIN_PORT: '1',
    HB_GITHUB_REPO: '',
    HB_DOCKER_BIN: '/usr/bin/false',
  });
  server = createApp(new Hb(s), buildConfig(s, {}));
  await new Promise<void>((r) => server.listen(port, '127.0.0.1', () => r()));
});

after(() => {
  server.close();
  fs.rmSync(root, { recursive: true, force: true });
});

test('without a session, data is refused but the session check answers', async () => {
  assert.equal((await request('/api/overview')).status, 401);
  const s = await request('/api/session');
  assert.equal(s.status, 200);
  assert.deepEqual(JSON.parse(s.body), { authenticated: false, app: 'shop' });
});

test('a Host that is not this server is refused (DNS rebinding)', async () => {
  assert.equal((await request('/api/session', { host: 'evil.example:80' })).status, 403);
  assert.equal((await request('/api/session', { host: `hb.localhost:${port + 1}` })).status, 403);
});

test('cross-site requests and foreign origins are refused', async () => {
  assert.equal((await request('/api/session', { headers: { 'sec-fetch-site': 'cross-site' } })).status, 403);
  assert.equal((await request('/api/session', { headers: { origin: 'https://evil.example' } })).status, 403);
});

test('a wrong token is refused outright; the right one opens the API', async () => {
  assert.equal((await request('/api/overview', { headers: { 'x-hb-dash-token': 'nope' } })).status, 403);
  const ok = await request('/api/action-types', { headers: { 'x-hb-dash-token': TOKEN } });
  assert.equal(ok.status, 200);
  const types = JSON.parse(ok.body) as { type: string }[];
  assert.ok(types.some((t) => t.type === 'deploy'));
});

test('changes must be JSON', async () => {
  const r = await request('/api/actions', { method: 'POST', headers: { 'x-hb-dash-token': TOKEN, 'content-type': 'text/plain' }, body: '{}' });
  assert.equal(r.status, 415);
});

test('a one-time code signs a browser in once, with a strict HttpOnly cookie', async () => {
  const mint = await request('/api/login-codes', { method: 'POST', headers: { 'x-hb-dash-token': TOKEN, 'content-type': 'application/json' }, body: '{}' });
  assert.equal(mint.status, 200);
  const { code, url } = JSON.parse(mint.body);
  assert.match(url, new RegExp(`^http://hb\\.localhost:${port}/login\\?code=[0-9a-f]{32}$`));

  const signIn = await request('/api/session', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ code }) });
  assert.equal(signIn.status, 200);
  const cookie = String(signIn.headers['set-cookie']);
  assert.match(cookie, /^hb_dash_shop=[0-9a-f]{64}; HttpOnly; SameSite=Strict; Path=\//);

  const again = await request('/api/session', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ code }) });
  assert.equal(again.status, 401, 'a code works once');

  const session = cookie.split(';')[0];
  assert.equal((await request('/api/actions', { headers: { cookie: session } })).status, 200);
});

test('minting a code needs the token, not a session', async () => {
  assert.equal((await request('/api/login-codes', { method: 'POST', headers: { 'content-type': 'application/json' }, body: '{}' })).status, 401);
});

test('the UI is served from dist, with an SPA fallback and no path escape', async () => {
  const page = await request('/deployments/abc');
  assert.equal(page.status, 200);
  assert.match(page.body, /<title>hb<\/title>/);
  assert.match(String(page.headers['content-security-policy']), /default-src 'self'/);
  assert.equal(page.headers['x-frame-options'], 'DENY');
  const asset = await request('/assets/app.js');
  assert.match(String(asset.headers['cache-control']), /immutable/);
  const escape = await request('/..%2f..%2foutside.txt');
  assert.doesNotMatch(escape.body, /secret/);
});

test('the UI moves to hb.localhost, where the cookie lives', async () => {
  const r = await request('/production', { host: `127.0.0.1:${port}` });
  assert.equal(r.status, 307);
  assert.equal(r.headers.location, `http://hb.localhost:${port}/production`);
});

test('the token file must be private and outside the repositories', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'hb-token-'));
  const f = path.join(dir, 'dash.env');
  fs.writeFileSync(f, `HB_DASH_TOKEN=${TOKEN}\n`, { mode: 0o644 });
  assert.throws(() => readToken(f, []), DashConfigError);
  fs.chmodSync(f, 0o600);
  assert.equal(readToken(f, []), TOKEN);
  assert.throws(() => readToken(f, [dir]), /inside a repository/);
  fs.writeFileSync(f, 'HB_DASH_TOKEN=short\n', { mode: 0o600 });
  assert.throws(() => readToken(f, []), /at least 32/);
  fs.rmSync(dir, { recursive: true, force: true });
});
