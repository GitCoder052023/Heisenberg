// The MCP server over real stdio, against a throwaway manifest:
//
//   node --test tests/mcp-server.test.mjs
//
// Everything lives in a temporary directory (paths.root, HOME), and the ports
// are far from the defaults, so nothing here can touch a real deployment. Only
// read tools and argument validation are exercised: no tool that would reach
// Docker or GitHub is called.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const HOME_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SERVER = path.join(HOME_DIR, 'mcp', 'server.ts');
const VERSION = fs.readFileSync(path.join(HOME_DIR, 'VERSION'), 'utf8').trim();

const EXPECTED_TOOLS = [
  'hb_overview', 'hb_production', 'hb_deployments', 'hb_deployment', 'hb_job_log', 'hb_runners', 'hb_config',
  'hb_incident', 'hb_actions', 'hb_action', 'hb_logs',
  'hb_deploy', 'hb_rollback', 'hb_autodeploy', 'hb_offline', 'hb_online', 'hb_runners_up', 'hb_runners_down',
  'hb_ci_rerun_failed', 'hb_ci_cancel', 'hb_verify', 'hb_doctor', 'hb_status',
];

function makeApp(manifest) {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'hb-mcp-test-')));
  const home = path.join(dir, 'home');
  const root = path.join(dir, 'root');
  fs.mkdirSync(home);
  const config = path.join(dir, 'heisenberg.json');
  const body =
    manifest ??
    {
      name: 'mcptest',
      domain: 'api.example.com',
      source: { git: 'https://github.com/example/demo.git', branch: 'main' },
      ports: { gateway: 18490, admin: 18491, dashboard: 18492, tunnelMetrics: 18493 },
      network: { subnet: '172.31.249.0/24' },
      paths: { root },
    };
  fs.writeFileSync(config, typeof body === 'string' ? body : JSON.stringify(body, null, 2));
  return { dir, home, root, config };
}

class Client {
  constructor(app) {
    const env = { ...process.env, HOME: app.home };
    for (const k of Object.keys(env)) if (k.startsWith('HB_')) delete env[k];
    this.child = spawn(process.execPath, ['--disable-warning=ExperimentalWarning', SERVER, '--config', app.config], {
      stdio: ['pipe', 'pipe', 'pipe'],
      env,
    });
    this.raw = [];
    this.byId = new Map();
    this.waiters = new Map();
    this.unmatched = [];
    this.stderr = '';
    this.child.stderr.setEncoding('utf8');
    this.child.stderr.on('data', (d) => (this.stderr += d));
    readline.createInterface({ input: this.child.stdout }).on('line', (line) => {
      this.raw.push(line);
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {
        return;
      }
      const key = msg && !Array.isArray(msg) ? JSON.stringify(msg.id ?? null) : 'batch';
      const w = this.waiters.get(key);
      if (w) {
        this.waiters.delete(key);
        w(msg);
      } else this.unmatched.push(msg);
    });
    this.nextId = 1;
  }

  /** Waits for the reply whose id is `id` (null for errors without an id). */
  reply(id, ms = 30_000) {
    const key = JSON.stringify(id);
    const early = this.unmatched.findIndex((m) => !Array.isArray(m) && JSON.stringify(m.id ?? null) === key);
    if (early >= 0) return Promise.resolve(this.unmatched.splice(early, 1)[0]);
    return new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error(`no reply for id ${key}; stderr:\n${this.stderr}`)), ms);
      this.waiters.set(key, (m) => {
        clearTimeout(t);
        resolve(m);
      });
    });
  }

  sendRaw(text) {
    this.child.stdin.write(`${text}\n`);
  }

  request(method, params) {
    const id = this.nextId++;
    this.sendRaw(JSON.stringify({ jsonrpc: '2.0', id, method, ...(params === undefined ? {} : { params }) }));
    return this.reply(id);
  }

  notify(method, params) {
    this.sendRaw(JSON.stringify({ jsonrpc: '2.0', method, ...(params === undefined ? {} : { params }) }));
  }

  call(name, args) {
    return this.request('tools/call', { name, ...(args === undefined ? {} : { arguments: args }) });
  }

  async close() {
    if (this.child.exitCode !== null) return;
    const exited = new Promise((r) => this.child.once('exit', r));
    this.child.stdin.end();
    await exited;
  }
}

const textOf = (res) => res.result.content.map((c) => c.text).join('\n');

describe('hb mcp server', () => {
  let app;
  let client;

  before(async () => {
    app = makeApp();
    client = new Client(app);
    const init = await client.request('initialize', {
      protocolVersion: '2025-06-18',
      capabilities: {},
      clientInfo: { name: 'test', version: '1' },
    });
    assert.equal(init.result.protocolVersion, '2025-06-18');
    client.notify('notifications/initialized');
  });

  after(async () => {
    await client.close();
    fs.rmSync(app.dir, { recursive: true, force: true });
  });

  test('initialize answers with the server identity and tools capability', async () => {
    const res = await client.request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 't', version: '1' } });
    assert.equal(res.jsonrpc, '2.0');
    assert.deepEqual(res.result.serverInfo.name, 'heisenberg');
    assert.equal(res.result.serverInfo.version, VERSION);
    assert.deepEqual(res.result.capabilities, { tools: { listChanged: false } });
    assert.match(res.result.instructions, /hb_overview/);
  });

  test('negotiates a supported protocol version and falls back to the latest', async () => {
    for (const v of ['2025-06-18', '2025-03-26', '2024-11-05']) {
      const res = await client.request('initialize', { protocolVersion: v, capabilities: {} });
      assert.equal(res.result.protocolVersion, v);
    }
    for (const v of ['1999-01-01', undefined, 42]) {
      const res = await client.request('initialize', { protocolVersion: v, capabilities: {} });
      assert.equal(res.result.protocolVersion, '2025-06-18');
    }
  });

  test('ping', async () => {
    const res = await client.request('ping');
    assert.deepEqual(res.result, {});
  });

  test('tools/list: every tool has a description, schemas and annotations', async () => {
    const res = await client.request('tools/list', {});
    const tools = res.result.tools;
    assert.deepEqual(tools.map((t) => t.name).sort(), [...EXPECTED_TOOLS].sort());
    for (const t of tools) {
      assert.match(t.name, /^hb_[a-z_]+$/);
      assert.ok(t.title, `${t.name} has a title`);
      assert.ok(t.description.length > 40, `${t.name} has a real description`);
      assert.equal(t.inputSchema.type, 'object', `${t.name} input schema`);
      assert.equal(t.inputSchema.additionalProperties, false, `${t.name} refuses unknown arguments`);
      assert.equal(t.outputSchema.type, 'object', `${t.name} output schema`);
      assert.equal(t.annotations.title, t.title);
      for (const h of ['readOnlyHint', 'destructiveHint', 'idempotentHint', 'openWorldHint']) {
        assert.equal(typeof t.annotations[h], 'boolean', `${t.name}.annotations.${h}`);
      }
      // Nothing can ask hb to waive the CI gate.
      assert.doesNotMatch(JSON.stringify(t.inputSchema), /skip/i, `${t.name} must not offer a way to skip a gate`);
    }
    const byName = new Map(tools.map((t) => [t.name, t]));
    assert.equal(byName.get('hb_overview').annotations.readOnlyHint, true);
    assert.equal(byName.get('hb_deploy').annotations.readOnlyHint, false);
    assert.equal(byName.get('hb_deploy').annotations.destructiveHint, true);
    assert.equal(byName.get('hb_rollback').annotations.destructiveHint, true);
    assert.equal(byName.get('hb_offline').annotations.destructiveHint, true);
    assert.deepEqual(byName.get('hb_deploy').inputSchema.required, ['sha']);
    assert.equal(byName.get('hb_deploy').inputSchema.properties.waitSeconds.maximum, 900);
  });

  test('hb_config returns the resolved settings for this manifest', async () => {
    const res = await client.call('hb_config', {});
    assert.equal(res.result.isError, false, textOf(res));
    const s = res.result.structuredContent;
    assert.equal(s.app, 'mcptest');
    assert.equal(s.domain, 'api.example.com');
    assert.equal(fs.realpathSync(s.manifest), app.config);
    assert.equal(s.paths.root, app.root);
    assert.equal(s.settings.HB_GATEWAY_PORT, '18490');
    assert.equal(s.version, VERSION);
    assert.match(textOf(res), /hb config --check/);
  });

  test('a call without arguments is the same as empty arguments', async () => {
    const res = await client.call('hb_config');
    assert.equal(res.result.isError, false);
  });

  test('hb_actions starts empty, and hb_action reports an unknown id as a tool error', async () => {
    const res = await client.call('hb_actions', { limit: 5 });
    assert.equal(res.result.isError, false);
    assert.deepEqual(res.result.structuredContent, { actions: [] });
    const one = await client.call('hb_action', { id: '20260101T000000Z-deploy-abcdef' });
    assert.equal(one.result.isError, true);
    assert.match(textOf(one), /No action/);
  });

  test('hb_incident lists none and refuses names it did not list', async () => {
    const list = await client.call('hb_incident', {});
    assert.equal(list.result.isError, false);
    assert.deepEqual(list.result.structuredContent.incidents, []);
    const missing = await client.call('hb_incident', { file: '20260101T000000Z-soak-0123456789ab.md' });
    assert.equal(missing.result.isError, true);
    const sneaky = await client.call('hb_incident', { file: '../../etc/passwd.md' });
    assert.equal(sneaky.result.isError, true);
    assert.match(textOf(sneaky), /Invalid arguments/);
  });

  test('change tools validate their arguments before starting anything', async () => {
    const bad = [
      ['hb_deploy', { sha: 'not-a-sha' }, /sha/],
      ['hb_deploy', { sha: 'abc12' }, /sha/],
      ['hb_deploy', {}, /sha is required/],
      ['hb_deploy', { sha: 'abcdef1', skipCiGate: true }, /unknown argument "skipCiGate"/],
      ['hb_deploy', { sha: 'abcdef1', force: 'yes' }, /force must be boolean/],
      ['hb_deploy', { sha: 'abcdef1', waitSeconds: 901 }, /at most 900/],
      ['hb_rollback', { tag: 'abcdef1' }, /tag/],
      ['hb_autodeploy', { state: 'stop' }, /pause, resume/],
      ['hb_ci_cancel', { runId: 0 }, /at least 1/],
      ['hb_ci_rerun_failed', { runId: 1.5 }, /runId must be integer/],
      ['hb_ci_rerun_failed', { runId: '12' }, /runId must be integer/],
      ['hb_job_log', { jobId: -3 }, /at least 1/],
      ['hb_logs', { service: 'postgres' }, /app, gateway, redis/],
      ['hb_logs', { service: 'app', since: '10m; rm -rf /' }, /since/],
      ['hb_logs', { service: 'app', tail: 0 }, /at least 1/],
      ['hb_deployment', { sha: 'zzzzzzz' }, /sha/],
    ];
    for (const [name, args, re] of bad) {
      const res = await client.call(name, args);
      assert.ok(res.result, `${name} ${JSON.stringify(args)} is a result, not a protocol error`);
      assert.equal(res.result.isError, true, `${name} ${JSON.stringify(args)} should be refused`);
      assert.match(textOf(res), re, `${name} ${JSON.stringify(args)}`);
      assert.equal(res.result.structuredContent, undefined);
    }
    // Nothing was started.
    const actionsDir = path.join(app.root, 'actions');
    const started = fs.existsSync(actionsDir) ? fs.readdirSync(actionsDir) : [];
    assert.deepEqual(started, []);
  });

  test('arguments that are not an object are refused', async () => {
    const res = await client.call('hb_config', ['x']);
    assert.equal(res.result.isError, true);
    assert.match(textOf(res), /arguments must be object/);
  });

  test('an unknown tool is a protocol error', async () => {
    const res = await client.call('hb_frobnicate', {});
    assert.equal(res.error.code, -32602);
    assert.match(res.error.message, /Unknown tool/);
    const noName = await client.request('tools/call', {});
    assert.equal(noName.error.code, -32602);
  });

  test('an unknown method is -32601', async () => {
    const res = await client.request('resources/list', {});
    assert.equal(res.error.code, -32601);
  });

  test('malformed JSON is -32700 and the server keeps going', async () => {
    client.sendRaw('{"jsonrpc": "2.0", "id": 9999, "method": ');
    const res = await client.reply(null);
    assert.equal(res.error.code, -32700);
    assert.equal(res.id, null);
    const ping = await client.request('ping');
    assert.deepEqual(ping.result, {});
  });

  test('invalid requests are -32600', async () => {
    client.sendRaw(JSON.stringify({ id: 7001, method: 'ping' }));
    const noVersion = await client.reply(7001);
    assert.equal(noVersion.error.code, -32600);
    client.sendRaw(JSON.stringify({ jsonrpc: '2.0', id: 7002, method: 5 }));
    const badMethod = await client.reply(7002);
    assert.equal(badMethod.error.code, -32600);
    client.sendRaw(JSON.stringify({ jsonrpc: '2.0', id: 7003, method: 'tools/list', params: [1] }));
    const badParams = await client.reply(7003);
    assert.equal(badParams.error.code, -32602);
  });

  test('notifications get no reply', async () => {
    const before = client.raw.length;
    client.notify('notifications/initialized');
    client.notify('notifications/cancelled', { requestId: 123456 });
    client.notify('something/unknown');
    // A request after them: its reply is the only new line.
    await client.request('ping');
    assert.equal(client.raw.length, before + 1);
  });

  test('nothing but JSON-RPC reaches stdout', async () => {
    await client.request('ping');
    assert.ok(client.raw.length > 10);
    for (const line of client.raw) {
      const msg = JSON.parse(line);
      const all = Array.isArray(msg) ? msg : [msg];
      for (const m of all) {
        assert.equal(m.jsonrpc, '2.0', line);
        assert.ok('result' in m !== 'error' in m, `exactly one of result and error: ${line}`);
      }
    }
    assert.match(client.stderr, /MCP server on stdio/);
  });
});

describe('hb mcp server with a bad manifest', () => {
  test('still initializes, and every tool call says what is wrong', async () => {
    const app = makeApp('{"name": "mcpbad", "domain": "api.example.com", "app": {"prot": 3000}}');
    const client = new Client(app);
    try {
      const init = await client.request('initialize', { protocolVersion: '2024-11-05', capabilities: {} });
      assert.equal(init.result.protocolVersion, '2024-11-05');
      const list = await client.request('tools/list');
      assert.equal(list.result.tools.length, EXPECTED_TOOLS.length);
      for (const name of ['hb_config', 'hb_actions']) {
        const res = await client.call(name, {});
        assert.equal(res.result.isError, true);
        assert.match(textOf(res), /not a valid manifest/);
        assert.match(textOf(res), /app\.port/);
      }
      // Fixed on disk: the next call loads it.
      fs.writeFileSync(
        app.config,
        JSON.stringify({ name: 'mcpbad', domain: 'api.example.com', ports: { gateway: 18490, admin: 18491, dashboard: 18492 }, paths: { root: app.root } })
      );
      const fixed = await client.call('hb_config', {});
      assert.equal(fixed.result.isError, false, textOf(fixed));
      assert.equal(fixed.result.structuredContent.app, 'mcpbad');
      for (const line of client.raw) assert.equal(JSON.parse(line).jsonrpc, '2.0');
    } finally {
      await client.close();
      fs.rmSync(app.dir, { recursive: true, force: true });
    }
  });
});
