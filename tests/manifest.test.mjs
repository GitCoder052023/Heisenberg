// node --test tests/manifest.test.mjs
//
// lib/manifest.js runs under osascript in production; it is plain JavaScript,
// so node can test it directly. The shell suites (tests/config.test.sh) cover
// the same code end to end through osascript.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';

const require = createRequire(import.meta.url);
const m = require('../lib/manifest.js');
const schema = JSON.parse(readFileSync(new URL('../schema/heisenberg.schema.json', import.meta.url), 'utf8'));

const load = (obj) => m.load(schema, typeof obj === 'string' ? obj : JSON.stringify(obj));
const values = (obj) => Object.fromEntries(load(obj).values);
const base = { name: 'demo', domain: 'api.example.com' };

// --- The JSON reader ------------------------------------------------------------

test('reads what JSON.parse reads', () => {
  const docs = [
    '{}', '[]', '0', '-1.5e3', '"x"', 'true', 'null',
    '{"a": [1, 2, {"b": null}], "c": "\\u00e9\\n\\t\\"\\\\\\/"}',
    ' \n\t{ "a" : 1 }\r\n',
    '{"emoji": "🚀", "deep": [[[[[]]]]]}',
    JSON.stringify(schema),
  ];
  for (const d of docs) assert.deepEqual(m.parseJson(d), JSON.parse(d), d.slice(0, 40));
});

test('refuses what JSON.parse refuses, saying where', () => {
  const bad = {
    '{"a": 1,}': 'line 1, column 9: trailing comma before }',
    '[1, 2,]': 'trailing comma before ]',
    "{'a': 1}": 'expected a "key"',
    '{"a" 1}': "expected ':'",
    '{"a": 1 "b": 2}': "expected ',' or '}'",
    '{"a": tru}': 'expected a value',
    '{"a": "x\ny"}': 'control character',
    '{"a": "\\q"}': 'bad escape',
    '{"a": 01}': "expected ',' or '}'",
    '{"a": 1} x': 'after the end',
    '{"a": "open': 'unterminated string',
    '': 'expected a value, found the end of the file',
    '{\n  "a": 1\n  "b": 2\n}': 'line 3, column 3',
  };
  for (const [doc, msg] of Object.entries(bad)) {
    assert.throws(() => JSON.parse(doc));
    assert.throws(() => m.parseJson(doc), (e) => e.message.includes(msg), `${JSON.stringify(doc)} -> ${msg}`);
  }
});

test('refuses duplicate keys, which JSON.parse would quietly collapse', () => {
  assert.throws(() => m.parseJson('{"a": 1, "b": {"c": 1, "c": 2}}'), /"c" appears twice/);
});

test('refuses comments', () => {
  assert.throws(() => m.parseJson('{"a": 1 /* no */}'), /comments are not allowed/);
  assert.throws(() => m.parseJson('// no\n{}'), /comments are not allowed/);
});

test('skips a byte-order mark', () => {
  assert.deepEqual(m.parseJson('﻿{"a": 1}'), { a: 1 });
});

// --- The schema -----------------------------------------------------------------

test('every leaf names a distinct HB_ variable', () => {
  const envs = m.leaves(schema).map((l) => l.env);
  assert.ok(envs.length > 100);
  assert.equal(new Set(envs).size, envs.length);
  for (const e of envs) assert.match(e, /^HB_[A-Z0-9_]+$/);
});

test('every object in the schema refuses unknown keys', () => {
  (function walk(node, path) {
    if (node.type === 'object' && node.properties && !node['x-hb-env']) {
      assert.equal(node.additionalProperties, false, path || '(top)');
      for (const [k, v] of Object.entries(node.properties)) walk(v, path ? `${path}.${k}` : k);
    }
  })(schema, '');
});

test('every schema default converts cleanly', () => {
  assert.doesNotThrow(() => m.defaults(schema));
});

test('the templates and the example are valid manifests', () => {
  const example = readFileSync(new URL('../examples/hello-node/heisenberg.json', import.meta.url), 'utf8');
  assert.equal(load(example).errors, undefined);
  const template = readFileSync(new URL('../templates/heisenberg.json.template', import.meta.url), 'utf8')
    .replace(/__APP_PORT__/g, '3000').replace(/__REDIS__/g, 'false').replace(/__[A-Z_]+__/g, 'x');
  assert.deepEqual(load(template).errors, undefined);
});

// --- Conversion -----------------------------------------------------------------

test('values become the strings the shell modules expect', () => {
  const v = values({
    ...base,
    app: { port: 8080, readOnly: false },
    resources: { cpus: 1.5, minCpus: 0.25 },
    gateway: { methods: ['GET', 'POST'], blockedPrefixes: [] },
    ci: { required: true },
    incidents: { github: false, labels: ['a', 'b'] },
  });
  assert.equal(v.HB_APP_PORT, '8080');
  assert.equal(v.HB_APP_READ_ONLY, 'off');
  assert.equal(v.HB_APP_CPUS, '1.5');
  assert.equal(v.HB_APP_CPUS_MIN, '0.25');
  assert.equal(v.HB_ALLOWED_METHODS, 'GET POST');
  assert.equal(v.HB_BLOCKED_PREFIXES, '');
  assert.equal(v.HB_CI_GATE, 'required');
  assert.equal(v.HB_INCIDENTS, 'off');
  assert.equal(v.HB_INCIDENT_LABELS, 'a,b');
});

test('only keys the manifest sets are produced, so defaults stay with defaults.env', () => {
  assert.deepEqual(Object.keys(values(base)).sort(), ['HB_APP_NAME', 'HB_SERVER_NAME']);
});

test('$schema is allowed and ignored', () => {
  assert.deepEqual(Object.keys(values({ $schema: schema.$id, ...base })).sort(), ['HB_APP_NAME', 'HB_SERVER_NAME']);
});

test('every problem is reported, with its path', () => {
  const r = load({
    ...base,
    app: { prot: 1, port: 1.5 },
    redis: { enabled: 'yes', eviction: 'lru' },
    gateway: { methods: ['GET', 7], webhooks: { paths: '/a' } },
    ports: null,
    stray: 1,
  });
  assert.deepEqual(r.errors, [
    'app.prot: not a setting (did you mean "app.port"?)',
    'app.port: must be a whole number, not 1.5',
    'redis.enabled: must be true or false, not a string',
    'redis.eviction: must be one of noeviction, allkeys-lru, allkeys-lfu, volatile-lru, volatile-lfu, volatile-ttl, allkeys-random, volatile-random (not "lru")',
    'gateway.methods: item 2 must be a string, not a number',
    'gateway.webhooks.paths: must be a list of strings, not a string',
    'ports: must be an object ({ ... }), not null',
    'stray: not a setting',
  ]);
});

test('list items may not hide a separator', () => {
  assert.match(load({ ...base, gateway: { blockedPrefixes: ['/a /b'] } }).errors[0], /may not contain spaces/);
  assert.match(load({ ...base, runners: { labels: ['a,b'] } }).errors[0], /may not contain spaces or ','/);
  assert.match(load({ ...base, gateway: { blockedPrefixes: [''] } }).errors[0], /is empty/);
});

test('strings may not break lines', () => {
  assert.match(load({ ...base, deploy: { smoke: 'a\nb' } }).errors[0], /line breaks/);
});

test('negative numbers are refused', () => {
  assert.match(load({ ...base, ports: { gateway: -1 } }).errors[0], /may not be negative/);
});

test('a manifest that is not an object is refused', () => {
  assert.match(load('[]').errors[0], /must be a JSON object/);
  assert.match(load('"x"').errors[0], /must be a JSON object/);
});

// --- envPolicy ------------------------------------------------------------------

test('envPolicy becomes rule lines in a fixed order', () => {
  const v = values({
    ...base,
    envPolicy: {
      minLength: { SECRET: 32 },
      forbidMatch: { DATABASE_URL: '(localhost|127\\.0\\.0\\.1)' },
      require: ['NODE_ENV', 'DATABASE_URL'],
      forbid: { NODE_ENV: ['development', 'test'], EMPTY: '' },
      requireMatch: { STRIPE_KEY: '^sk_live_' },
    },
  });
  assert.equal(v.HB_POLICY_RULES, [
    'require NODE_ENV',
    'require DATABASE_URL',
    'forbid NODE_ENV development',
    'forbid NODE_ENV test',
    'forbid EMPTY ',
    'require-match STRIPE_KEY ^sk_live_',
    'forbid-match DATABASE_URL (localhost|127\\.0\\.0\\.1)',
    'min-length SECRET 32',
  ].join('\n'));
});

test('envPolicy problems are reported', () => {
  const errs = load({
    ...base,
    envPolicy: {
      requir: [],
      require: ['OK', 'not-ok', 3],
      forbid: { A: [], B: ' padded', C: ['x\ny'] },
      requireMatch: { D: '' },
      minLength: { E: 0, F: '8' },
    },
  }).errors;
  assert.deepEqual(errs, [
    'envPolicy: unknown rule "requir" (did you mean "require"?)',
    'envPolicy.require: "not-ok" is not a variable name',
    'envPolicy.require: item 3 must be a string, not a number',
    'envPolicy.forbid.A: the list is empty',
    'envPolicy.forbid.B: may not start or end with a space',
    'envPolicy.forbid.C: may not contain line breaks',
    'envPolicy.requireMatch.D: an empty pattern matches everything',
    'envPolicy.minLength.E: must be a whole number of at least 1',
    'envPolicy.minLength.F: must be a whole number of at least 1',
  ]);
});

// --- from-env (hb config --migrate) ---------------------------------------------

test('the old format converts to a manifest that loads to the same values', () => {
  const pairs = [
    'HB_APP_NAME', 'shop', 'HB_SERVER_NAME', 'api.shop.io', 'HB_APP_PORT', '8000',
    'HB_APP_CPUS', '1.5', 'HB_REDIS', 'on', 'HB_CI_GATE', 'required', 'HB_INCIDENTS', 'off',
    'HB_HOOK_PATHS', ' /a  /b ', 'HB_RUNNERS_LABELS', 'self-hosted, linux',
    'HB_SMOKE_CMD', 'curl "$HB_SMOKE_URL"', 'HB_UNKNOWN', 'x',
  ];
  const r = m.fromEnv(schema, 'require NODE_ENV\n# note\nforbid NODE_ENV development\nforbid NODE_ENV test\nmin-length S 8\n', pairs);
  assert.deepEqual(r.errors, []);
  assert.deepEqual(r.skipped, ['HB_UNKNOWN']);
  assert.equal(r.manifest.$schema, schema.$id);
  assert.equal(r.manifest.app.port, 8000);
  assert.equal(r.manifest.redis.enabled, true);
  assert.equal(r.manifest.ci.required, true);
  assert.equal(r.manifest.incidents.github, false);
  assert.deepEqual(r.manifest.gateway.webhooks.paths, ['/a', '/b']);
  assert.deepEqual(r.manifest.runners.labels, ['self-hosted', 'linux']);
  assert.deepEqual(r.manifest.envPolicy, { require: ['NODE_ENV'], forbid: { NODE_ENV: ['development', 'test'] }, minLength: { S: 8 } });

  const v = values(r.manifest);
  assert.equal(v.HB_APP_PORT, '8000');
  assert.equal(v.HB_APP_CPUS, '1.5');
  assert.equal(v.HB_REDIS, 'on');
  assert.equal(v.HB_HOOK_PATHS, '/a /b');
  assert.equal(v.HB_RUNNERS_LABELS, 'self-hosted,linux');
  assert.equal(v.HB_SMOKE_CMD, 'curl "$HB_SMOKE_URL"');
});

test('a value that does not convert is kept, for the loader to report', () => {
  const r = m.fromEnv(schema, '', ['HB_REDIS', 'maybe', 'HB_APP_PORT', '30x']);
  assert.equal(r.manifest.redis.enabled, 'maybe');
  assert.equal(r.manifest.app.port, '30x');
  assert.match(load(r.manifest).errors.join('\n'), /redis.enabled: must be true or false/);
});

test('an unconvertible policy line is an error', () => {
  assert.deepEqual(m.fromEnv(schema, 'allow X\n', []).errors, ['policy line 1: cannot convert "allow X"']);
});

// --- The osascript entry point --------------------------------------------------

test('run() answers in the protocol lib/config.sh reads', () => {
  const s = JSON.stringify(schema);
  const ok = m.run(['load', s, JSON.stringify({ ...base, deploy: { smoke: "it's" } })]);
  assert.equal(ok, "#ok\nHB_APP_NAME='demo'\nHB_SERVER_NAME='api.example.com'\nHB_SMOKE_CMD='it'\\''s'");
  assert.match(m.run(['load', s, '{']), /^#error\nnot valid JSON: line 1, column 2/);
  assert.match(m.run(['nope', s]), /^#error\nunknown command: nope/);
  assert.match(m.run(['keys', s]), /^#ok\nHB_APP_NAME name\nHB_SERVER_NAME domain\n/);
  assert.match(m.run(['load', 'not json']), /^#error\ninternal:/);
});
