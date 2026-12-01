// Runs one action, detached from the server that started it.
//
// A deploy takes minutes and ends in a production cutover. If the dashboard or
// the MCP server is restarted -- or crashes -- in the middle of that, the
// deploy must carry on exactly as it would in a terminal. So the server does
// not own the command's process: it starts this small runner in its own
// process group and walks away. The runner owns the command, writes every line
// with a timestamp to the action's log, and records the exit code in the
// action's metadata. The servers only ever read those two files.
//
//   node action-runner.mjs <spec.json>
import { spawn } from 'node:child_process';
import fs from 'node:fs';

const spec = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const log = fs.openSync(spec.logFile, 'a');

const write = (text) => fs.writeSync(log, `${Date.now()}\t${text}\n`);

function updateMeta(patch) {
  const meta = JSON.parse(fs.readFileSync(spec.metaFile, 'utf8'));
  Object.assign(meta, patch);
  const tmp = `${spec.metaFile}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(meta, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, spec.metaFile);
}

let child = null;
let interrupted = false;

// Ctrl-C semantics: the signal goes to the command, which decides what an
// interruption means. Only read-only actions are interruptible (actions.ts).
const onSignal = () => {
  interrupted = true;
  write('[hb] interrupt requested; sending SIGINT');
  if (child && child.exitCode === null) child.kill('SIGINT');
};
process.on('SIGINT', onSignal);
process.on('SIGTERM', onSignal);
process.on('SIGHUP', () => {});

function runStep(step) {
  return new Promise((resolve) => {
    write(`$ ${[step.cmd.endsWith('/bin/hb') ? 'hb' : step.cmd, ...step.args].join(' ')}`);
    child = spawn(step.cmd, step.args, { cwd: step.cwd, env: spec.env, stdio: ['ignore', 'pipe', 'pipe'] });
    for (const stream of [child.stdout, child.stderr]) {
      let buf = '';
      stream.setEncoding('utf8');
      stream.on('data', (chunk) => {
        buf += chunk;
        const parts = buf.split(/\r\n|\n|\r/);
        buf = parts.pop();
        for (const p of parts) write(p);
      });
      stream.on('end', () => {
        if (buf) write(buf);
        buf = '';
      });
    }
    child.on('error', (err) => {
      write(`[hb] could not start ${step.cmd}: ${err.message}`);
      resolve(127);
    });
    child.on('close', (code, signal) => {
      child = null;
      resolve(code ?? (signal ? 128 + (signal === 'SIGINT' ? 2 : 15) : 1));
    });
  });
}

async function main() {
  updateMeta({ pid: process.pid });
  let code = 0;
  for (const step of spec.steps) {
    code = await runStep(step);
    if (code !== 0 || interrupted) break;
  }
  write(`[hb] exit ${code}`);
  updateMeta({
    status: interrupted ? 'interrupted' : code === 0 ? 'succeeded' : 'failed',
    exitCode: code,
    endedAt: new Date().toISOString(),
  });
  fs.closeSync(log);
  try {
    fs.unlinkSync(process.argv[2]);
  } catch {
    /* already gone */
  }
}

main().catch((err) => {
  write(`[hb] runner crashed: ${err.stack || err}`);
  updateMeta({ status: 'failed', exitCode: null, endedAt: new Date().toISOString() });
  process.exit(1);
});
