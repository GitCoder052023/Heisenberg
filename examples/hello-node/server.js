// The smallest app that meets Heisenberg's contract:
//   - listens on one port (PORT, default 3000)
//   - GET /health  -> 200 while the process is up
//   - GET /ready   -> 200 once it can serve, 503 before
//   - stops cleanly on SIGTERM
//
// BEHAVIOUR (env, or the file ./behaviour baked into the image) exists so the
// end-to-end tests can ship a release that fails each gate on purpose:
//   healthy | never-ready | crash-after-ready | errors-after-ready | slow-start
'use strict';
const http = require('node:http');
const fs = require('node:fs');

const port = Number(process.env.PORT || 3000);
let behaviour = process.env.BEHAVIOUR || 'healthy';
try { behaviour = fs.readFileSync(__dirname + '/behaviour', 'utf8').trim() || behaviour; } catch {}
const version = (() => { try { return fs.readFileSync(__dirname + '/version', 'utf8').trim(); } catch { return 'dev'; } })();

const started = Date.now();
let ready = behaviour !== 'slow-start';
if (behaviour === 'slow-start') setTimeout(() => { ready = true; }, 5000);
if (behaviour === 'never-ready') ready = false;

const server = http.createServer((req, res) => {
  const json = (code, body) => {
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(JSON.stringify(body));
  };
  if (req.url === '/health') return json(200, { status: 'up', version });
  if (req.url === '/ready') return ready ? json(200, { status: 'ready', version }) : json(503, { status: 'starting' });
  if (behaviour === 'errors-after-ready') return json(500, { error: 'boom' });
  if (req.url === '/') return json(200, { hello: 'world', version, uptime_s: Math.round((Date.now() - started) / 1000) });
  return json(404, { error: 'not_found' });
});

server.listen(port, () => {
  console.log(JSON.stringify({ msg: 'listening', port, version, behaviour }));
  if (behaviour === 'crash-after-ready') {
    setTimeout(() => { console.error('FATAL: simulated crash'); process.exit(1); }, 8000);
  }
});

const stop = () => server.close(() => process.exit(0));
process.on('SIGTERM', stop);
process.on('SIGINT', stop);
