/**
 * hb mcp check: start the MCP server exactly as a client would (hb --config X
 * mcp), and prove it answers: initialize, tools/list, and one read tool that
 * needs the manifest. Any line on the server's stdout that is not JSON-RPC is
 * a failure, since a client would drop the connection over it.
 *
 *   node mcp/check.ts --hb /abs/bin/hb --config /abs/heisenberg.json
 */
import { spawn } from 'node:child_process';
import readline from 'node:readline';

function arg(name: string): string {
  const i = process.argv.indexOf(name);
  return i >= 0 ? (process.argv[i + 1] ?? '') : '';
}

const hb = arg('--hb');
const config = arg('--config');
if (!hb || !config) {
  process.stderr.write('usage: node mcp/check.ts --hb /path/to/hb --config /path/to/heisenberg.json\n');
  process.exit(2);
}

const TIMEOUT_MS = 30_000;
const child = spawn(hb, ['--config', config, 'mcp'], { stdio: ['pipe', 'pipe', 'pipe'] });
let stderr = '';
child.stderr.setEncoding('utf8');
child.stderr.on('data', (d: string) => {
  stderr += d;
});

const waiting = new Map<number, (msg: Record<string, unknown>) => void>();
let problem = '';

function fail(msg: string): never {
  process.stdout.write(`FAIL  ${msg}\n`);
  if (stderr.trim()) process.stdout.write(`server said:\n${stderr.trim().replace(/^/gm, '  ')}\n`);
  child.kill();
  process.exit(1);
}

readline.createInterface({ input: child.stdout }).on('line', (line) => {
  let msg: Record<string, unknown>;
  try {
    msg = JSON.parse(line);
  } catch {
    problem = `the server printed something that is not JSON-RPC on stdout: ${line.slice(0, 200)}`;
    return;
  }
  if (msg.jsonrpc !== '2.0') problem = `not a JSON-RPC 2.0 message: ${line.slice(0, 200)}`;
  const done = typeof msg.id === 'number' ? waiting.get(msg.id) : undefined;
  if (done) {
    waiting.delete(msg.id as number);
    done(msg);
  }
});

child.on('exit', (code) => {
  if (waiting.size) fail(`the server exited (status ${code}) before answering`);
});

let nextId = 1;
function request(method: string, params: Record<string, unknown> = {}): Promise<Record<string, unknown>> {
  const id = nextId++;
  return new Promise((resolve) => {
    const timer = setTimeout(() => fail(`no answer to ${method} within ${TIMEOUT_MS / 1000}s`), TIMEOUT_MS);
    waiting.set(id, (msg) => {
      clearTimeout(timer);
      if (problem) fail(problem);
      if (msg.error) fail(`${method}: ${JSON.stringify(msg.error)}`);
      resolve(msg.result as Record<string, unknown>);
    });
    child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
  });
}

process.stdout.write(`ok    node ${process.versions.node} (${process.execPath})\n`);
const init = await request('initialize', {
  protocolVersion: '2025-06-18',
  capabilities: {},
  clientInfo: { name: 'hb-mcp-check', version: '1' },
});
const info = init.serverInfo as { name: string; version: string };
process.stdout.write(`ok    initialize: ${info.name} ${info.version}, protocol ${init.protocolVersion}\n`);
child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`);

const list = await request('tools/list');
const tools = list.tools as { name: string }[];
process.stdout.write(`ok    tools/list: ${tools.length} tools\n`);

const cfg = await request('tools/call', { name: 'hb_config', arguments: {} });
if (cfg.isError) {
  const text = (cfg.content as { text: string }[])[0]?.text ?? '';
  fail(`hb_config reports a problem:\n${text.replace(/^/gm, '  ')}`);
}
const s = cfg.structuredContent as { app: string; manifest: string };
process.stdout.write(`ok    hb_config: ${s.app} (${s.manifest})\n`);
if (problem) fail(problem);

child.stdin.end();
child.kill();
process.exit(0);
