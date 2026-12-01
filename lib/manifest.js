// Reads heisenberg.json against schema/heisenberg.schema.json.
//
// Runs under macOS's built-in JavaScript (osascript -l JavaScript), so hb needs
// nothing installed to read its manifest on a Mac, and under Node on Linux and
// in the unit tests (tests/manifest.test.mjs). No platform API is used:
// lib/config.sh passes the file contents in as arguments and reads the result
// from stdout.
//
// The schema is the single map between the manifest and the HB_* settings the
// shell modules use: every leaf names its variable in "x-hb-env". Formats
// (ports, sizes, hostnames...) are checked afterwards by hb_validate_config, so
// they are checked the same way whether a value came from the manifest or from
// an environment variable. This file checks structure and types only.
//
// Commands (argv[0]); every result starts with "#ok" or "#error":
//   load     SCHEMA MANIFEST       -> HB_X='value' lines, shell-quoted
//   keys     SCHEMA                -> "HB_X path" lines, in schema order
//   defaults SCHEMA                -> "HB_X=value" for every leaf with a default
//   from-env SCHEMA POLICY [NAME VALUE]...
//                                  -> a manifest built from the old
//                                     heisenberg.env format (hb config --migrate)

'use strict';

// --- A strict JSON parser ---------------------------------------------------------
// JSON.parse in macOS's JavaScriptCore says "JSON Parse error: Expected '}'"
// with no position, and silently keeps the last of two equal keys. This one
// reports line:column and refuses duplicates. It returns plain JS values.

function parseJson(text) {
  let i = 0;
  const fail = (msg, at) => {
    const pos = at === undefined ? i : at;
    const before = text.slice(0, pos);
    const line = before.split('\n').length;
    const col = pos - before.lastIndexOf('\n');
    const err = new Error(`line ${line}, column ${col}: ${msg}`);
    err.isJson = true;
    throw err;
  };
  const ws = () => {
    for (;;) {
      const c = text[i];
      if (c === ' ' || c === '\t' || c === '\n' || c === '\r') { i++; continue; }
      if (c === '/' && (text[i + 1] === '/' || text[i + 1] === '*')) fail('comments are not allowed in JSON');
      return;
    }
  };
  const describe = (c) => (c === undefined ? 'the end of the file' : `'${c}'`);

  function value() {
    ws();
    const c = text[i];
    if (c === '{') return object();
    if (c === '[') return array();
    if (c === '"') return string();
    if (c === '-' || (c >= '0' && c <= '9')) return number();
    for (const [word, v] of [['true', true], ['false', false], ['null', null]]) {
      if (text.startsWith(word, i)) { i += word.length; return v; }
    }
    if (c === "'") fail('strings take double quotes');
    return fail(`expected a value, found ${describe(c)}`);
  }

  function object() {
    const out = {};
    i++; ws();
    if (text[i] === '}') { i++; return out; }
    for (;;) {
      ws();
      if (text[i] !== '"') fail(text[i] === '}' ? 'trailing comma before }' : `expected a "key", found ${describe(text[i])}`);
      const at = i;
      const key = string();
      if (Object.prototype.hasOwnProperty.call(out, key)) fail(`"${key}" appears twice in this object`, at);
      ws();
      if (text[i] !== ':') fail(`expected ':' after "${key}", found ${describe(text[i])}`);
      i++;
      out[key] = value();
      ws();
      if (text[i] === ',') { i++; continue; }
      if (text[i] === '}') { i++; return out; }
      fail(`expected ',' or '}', found ${describe(text[i])}`);
    }
  }

  function array() {
    const out = [];
    i++; ws();
    if (text[i] === ']') { i++; return out; }
    for (;;) {
      ws();
      if (text[i] === ']') fail('trailing comma before ]');
      out.push(value());
      ws();
      if (text[i] === ',') { i++; continue; }
      if (text[i] === ']') { i++; return out; }
      fail(`expected ',' or ']', found ${describe(text[i])}`);
    }
  }

  function string() {
    const start = i;
    i++;
    let out = '';
    for (;;) {
      const c = text[i];
      if (c === undefined) fail('unterminated string', start);
      if (c === '"') { i++; return out; }
      if (c < ' ') fail('control character in a string (write \\n, \\t...)');
      if (c !== '\\') { out += c; i++; continue; }
      const e = text[i + 1];
      const simple = { '"': '"', '\\': '\\', '/': '/', b: '\b', f: '\f', n: '\n', r: '\r', t: '\t' };
      if (e in simple) { out += simple[e]; i += 2; continue; }
      if (e === 'u' && /^[0-9a-fA-F]{4}$/.test(text.slice(i + 2, i + 6))) {
        out += String.fromCharCode(parseInt(text.slice(i + 2, i + 6), 16));
        i += 6;
        continue;
      }
      fail(`bad escape \\${e === undefined ? '' : e}`);
    }
  }

  function number() {
    const m = /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/.exec(text.slice(i));
    if (!m) fail('bad number');
    i += m[0].length;
    return Number(m[0]);
  }

  if (text.charCodeAt(0) === 0xfeff) i = 1;   // a BOM from some editors
  const result = value();
  ws();
  if (i < text.length) fail(`unexpected ${describe(text[i])} after the end of the manifest`);
  return result;
}

// --- The schema -------------------------------------------------------------------

// Every leaf, in schema order: { path, env, node }.
function leaves(schema) {
  const out = [];
  (function walk(node, path) {
    if (node['x-hb-env']) { out.push({ path, env: node['x-hb-env'], node }); return; }
    if (node.type === 'object' && node.properties) {
      for (const k of Object.keys(node.properties)) walk(node.properties[k], path ? `${path}.${k}` : k);
    }
  })(schema, '');
  return out;
}

function typeName(v) {
  if (v === null) return 'null';
  if (Array.isArray(v)) return 'a list';
  if (typeof v === 'object') return 'an object';
  if (typeof v === 'string') return 'a string';
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  return 'a number';
}

// The closest sibling key, for "did you mean". Levenshtein, case-insensitive.
function closest(word, candidates) {
  const dist = (a, b) => {
    a = a.toLowerCase(); b = b.toLowerCase();
    let prev = Array.from({ length: b.length + 1 }, (_, j) => j);
    for (let x = 1; x <= a.length; x++) {
      const cur = [x];
      for (let y = 1; y <= b.length; y++) {
        cur[y] = Math.min(prev[y] + 1, cur[y - 1] + 1, prev[y - 1] + (a[x - 1] === b[y - 1] ? 0 : 1));
      }
      prev = cur;
    }
    return prev[b.length];
  };
  let best = null, bestD = Infinity;
  for (const c of candidates) {
    const d = dist(word, c);
    if (d < bestD) { best = c; bestD = d; }
  }
  return bestD <= Math.max(2, Math.floor(word.length / 3)) ? best : null;
}

const ENV_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

// A leaf's value as the string the shell modules expect. Pushes problems onto
// errors and returns undefined for a value that cannot be used.
function convert(leaf, v, errors) {
  const { path, node } = leaf;
  const bad = (msg) => { errors.push(`${path}: ${msg}`); return undefined; };
  if (node['x-hb-kind'] === 'policy') return policyRules(path, v, errors);

  switch (node.type) {
    case 'string':
      if (typeof v !== 'string') return bad(`must be a string, not ${typeName(v)}`);
      if (/[\n\r\0]/.test(v)) return bad('may not contain line breaks');
      if (node.enum && v !== '' && node.enum.indexOf(v) < 0) return bad(`must be one of ${node.enum.join(', ')} (not "${v}")`);
      return v;
    case 'integer':
      if (typeof v !== 'number' || !Number.isInteger(v)) return bad(`must be a whole number, not ${typeof v === 'number' ? v : typeName(v)}`);
      if (v < 0) return bad('may not be negative');
      return String(v);
    case 'number':
      if (typeof v !== 'number' || !isFinite(v)) return bad(`must be a number, not ${typeName(v)}`);
      if (v < 0) return bad('may not be negative');
      return String(v);
    case 'boolean':
      if (typeof v !== 'boolean') return bad(`must be true or false, not ${typeName(v)}`);
      return v ? (node['x-hb-true'] || 'on') : (node['x-hb-false'] || 'off');
    case 'array': {
      if (!Array.isArray(v)) return bad(`must be a list of strings, not ${typeName(v)}`);
      const sep = node['x-hb-join'] || ' ';
      const parts = [];
      for (let n = 0; n < v.length; n++) {
        const item = v[n];
        if (typeof item !== 'string') return bad(`item ${n + 1} must be a string, not ${typeName(item)}`);
        if (item === '') return bad(`item ${n + 1} is empty`);
        if (/\s/.test(item) || item.indexOf(sep) >= 0) {
          return bad(`item ${n + 1} ("${item}") may not contain ${sep === ' ' ? 'spaces' : `spaces or '${sep}'`}`);
        }
        parts.push(item);
      }
      return parts.join(sep);
    }
    default:
      return bad(`unsupported type in the schema: ${node.type}`);
  }
}

// envPolicy -> the rule lines hb-guard.sh and lib/policy.sh read:
//   require KEY / forbid KEY VALUE / require-match KEY ERE /
//   forbid-match KEY ERE / min-length KEY N
const POLICY_RULES = { forbid: 'forbid', requireMatch: 'require-match', forbidMatch: 'forbid-match' };

function policyRules(path, v, errors) {
  const start = errors.length;
  const bad = (msg) => errors.push(`${path}${msg}`);
  if (v === null || typeof v !== 'object' || Array.isArray(v)) { bad(`: must be an object, not ${typeName(v)}`); return undefined; }
  const lines = [];
  const known = ['require', 'forbid', 'requireMatch', 'forbidMatch', 'minLength'];
  for (const rule of Object.keys(v)) {
    if (known.indexOf(rule) < 0) {
      const hint = closest(rule, known);
      bad(`: unknown rule "${rule}"${hint ? ` (did you mean "${hint}"?)` : ` (rules: ${known.join(', ')})`}`);
    }
  }
  const checkName = (where, key) => {
    if (!ENV_NAME.test(key)) { bad(`${where}: "${key}" is not a variable name`); return false; }
    return true;
  };
  if (v.require !== undefined) {
    if (!Array.isArray(v.require)) bad(`.require: must be a list of variable names, not ${typeName(v.require)}`);
    else v.require.forEach((k, n) => {
      if (typeof k !== 'string') bad(`.require: item ${n + 1} must be a string, not ${typeName(k)}`);
      else if (checkName('.require', k)) lines.push(`require ${k}`);
    });
  }
  for (const rule of Object.keys(POLICY_RULES)) {
    const map = v[rule];
    if (map === undefined) continue;
    if (map === null || typeof map !== 'object' || Array.isArray(map)) { bad(`.${rule}: must be an object of variable -> value, not ${typeName(map)}`); continue; }
    for (const k of Object.keys(map)) {
      if (!checkName(`.${rule}`, k)) continue;
      const values = Array.isArray(map[k]) ? map[k] : [map[k]];
      if (Array.isArray(map[k]) && map[k].length === 0) bad(`.${rule}.${k}: the list is empty`);
      values.forEach((val) => {
        if (typeof val !== 'string') bad(`.${rule}.${k}: must be a string or a list of strings, not ${typeName(val)}`);
        else if (/[\n\r\0]/.test(val)) bad(`.${rule}.${k}: may not contain line breaks`);
        else if (val !== val.trim()) bad(`.${rule}.${k}: may not start or end with a space`);
        else if (rule !== 'forbid' && val === '') bad(`.${rule}.${k}: an empty pattern matches everything`);
        else lines.push(`${POLICY_RULES[rule]} ${k} ${val}`);
      });
    }
  }
  if (v.minLength !== undefined) {
    const map = v.minLength;
    if (map === null || typeof map !== 'object' || Array.isArray(map)) bad(`.minLength: must be an object of variable -> length, not ${typeName(map)}`);
    else for (const k of Object.keys(map)) {
      if (!checkName('.minLength', k)) continue;
      if (typeof map[k] !== 'number' || !Number.isInteger(map[k]) || map[k] < 1) bad(`.minLength.${k}: must be a whole number of at least 1`);
      else lines.push(`min-length ${k} ${map[k]}`);
    }
  }
  return errors.length > start ? undefined : lines.join('\n');
}

// --- Commands ---------------------------------------------------------------------

const shellQuote = (s) => `'${s.split("'").join("'\\''")}'`;

function load(schema, text) {
  let manifest;
  try {
    manifest = parseJson(text);
  } catch (e) {
    if (e.isJson) return { errors: [`not valid JSON: ${e.message}`] };
    throw e;
  }
  const errors = [];
  if (manifest === null || typeof manifest !== 'object' || Array.isArray(manifest)) {
    return { errors: [`the manifest must be a JSON object ({ ... }), not ${typeName(manifest)}`] };
  }
  const byPath = {};
  for (const l of leaves(schema)) byPath[l.path] = l;
  const values = [];

  (function walk(obj, node, path) {
    const props = node.properties || {};
    for (const key of Object.keys(obj)) {
      const here = path ? `${path}.${key}` : key;
      const child = props[key];
      if (!child) {
        const hint = closest(key, Object.keys(props));
        errors.push(`${here}: not a setting${hint ? ` (did you mean "${path ? `${path}.` : ''}${hint}"?)` : ''}`);
        continue;
      }
      const v = obj[key];
      if (child['x-hb-env']) {
        const s = convert(byPath[here], v, errors);
        if (s !== undefined) values.push([child['x-hb-env'], s]);
      } else if (child.type === 'object') {
        if (v === null || typeof v !== 'object' || Array.isArray(v)) errors.push(`${here}: must be an object ({ ... }), not ${typeName(v)}`);
        else walk(v, child, here);
      } else if (child.type === 'string' && typeof v !== 'string') {
        errors.push(`${here}: must be a string, not ${typeName(v)}`);   // "$schema"
      }
    }
  })(manifest, schema, '');

  return errors.length ? { errors } : { values };
}

function defaults(schema) {
  const out = [];
  for (const l of leaves(schema)) {
    if (l.node.default === undefined) continue;
    const errors = [];
    const s = convert(l, l.node.default, errors);
    if (errors.length) throw new Error(`schema default of ${l.path}: ${errors.join('; ')}`);
    out.push(`${l.env}=${s}`);
  }
  return out;
}

// The old KEY=value format -> a manifest. Lenient on purpose: a value that
// does not convert is kept as written, so the load that follows reports it
// with the manifest's own messages.
function fromEnv(schema, policyText, pairs) {
  const byEnv = {};
  for (const l of leaves(schema)) byEnv[l.env] = l;
  const manifest = schema.properties.$schema ? { $schema: schema.$id } : {};
  const errors = [];
  const skipped = [];
  const set = (path, v) => {
    const parts = path.split('.');
    let o = manifest;
    for (let n = 0; n < parts.length - 1; n++) o = o[parts[n]] = o[parts[n]] || {};
    o[parts[parts.length - 1]] = v;
  };
  // Schema order, so the manifest reads in the same order as the reference.
  const given = {};
  for (let n = 0; n + 1 < pairs.length; n += 2) given[pairs[n]] = pairs[n + 1];
  for (const name of Object.keys(given)) if (!byEnv[name] && name !== 'HB_POLICY_FILE') skipped.push(name);

  for (const l of leaves(schema)) {
    if (l.node['x-hb-kind'] === 'policy') {
      if (policyText.trim() !== '') {
        const p = policyFromRules(policyText, errors);
        if (p) set(l.path, p);
      }
      continue;
    }
    if (!(l.env in given)) continue;
    const raw = given[l.env];
    const node = l.node;
    let v = raw;
    if (node.type === 'integer' && /^[0-9]+$/.test(raw)) v = Number(raw);
    else if (node.type === 'number' && /^[0-9]+(\.[0-9]+)?$/.test(raw)) v = Number(raw);
    else if (node.type === 'boolean') {
      if (raw === (node['x-hb-true'] || 'on')) v = true;
      else if (raw === (node['x-hb-false'] || 'off')) v = false;
    } else if (node.type === 'array') {
      const sep = node['x-hb-join'] || ' ';
      v = (sep === ' ' ? raw.split(/\s+/) : raw.split(sep).map((s) => s.trim())).filter((s) => s !== '');
    }
    set(l.path, v);
  }
  return { manifest, errors, skipped };
}

function policyFromRules(text, errors) {
  const p = {};
  const add = (rule, key, val) => {
    p[rule] = p[rule] || {};
    if (p[rule][key] === undefined) p[rule][key] = val;
    else p[rule][key] = [].concat(p[rule][key], val);
  };
  text.split('\n').forEach((line, n) => {
    const t = line.replace(/^\s+/, '');
    if (t === '' || t[0] === '#') return;
    const m = /^(\S+)\s+(\S+)\s*(.*?)\s*$/.exec(t);
    if (!m) { errors.push(`policy line ${n + 1}: expected "rule KEY [value]"`); return; }
    const [, rule, key, arg] = m;
    if (rule === 'require') (p.require = p.require || []).push(key);
    else if (rule === 'forbid') add('forbid', key, arg);
    else if (rule === 'require-match') add('requireMatch', key, arg);
    else if (rule === 'forbid-match') add('forbidMatch', key, arg);
    else if (rule === 'min-length' && /^[0-9]+$/.test(arg)) { p.minLength = p.minLength || {}; p.minLength[key] = Number(arg); }
    else errors.push(`policy line ${n + 1}: cannot convert "${t}"`);
  });
  return Object.keys(p).length ? p : null;
}

function main(argv) {
  const cmd = argv[0];
  const schema = JSON.parse(argv[1]);
  switch (cmd) {
    case 'load': {
      const r = load(schema, argv[2]);
      if (r.errors) return ['#error'].concat(r.errors).join('\n');
      return ['#ok'].concat(r.values.map(([k, v]) => `${k}=${shellQuote(v)}`)).join('\n');
    }
    case 'keys':
      return ['#ok'].concat(leaves(schema).map((l) => `${l.env} ${l.path}`)).join('\n');
    case 'defaults':
      return ['#ok'].concat(defaults(schema)).join('\n');
    case 'from-env': {
      const r = fromEnv(schema, argv[2], argv.slice(3));
      if (r.errors.length) return ['#error'].concat(r.errors).join('\n');
      return ['#ok', `#skipped ${r.skipped.join(' ')}`, JSON.stringify(r.manifest, null, 2)].join('\n');
    }
    default:
      return `#error\nunknown command: ${cmd}`;
  }
}

// osascript calls run(argv) and prints what it returns.
// eslint-disable-next-line no-unused-vars
function run(argv) {
  try {
    return main(argv);
  } catch (e) {
    return `#error\ninternal: ${e && e.message ? e.message : e}`;
  }
}

if (typeof module === 'object' && module.exports) {
  module.exports = { parseJson, leaves, load, defaults, fromEnv, policyRules, closest, run };
  // `node lib/manifest.js <command> ...`, as lib/config.sh runs it on Linux.
  if (typeof require === 'function' && require.main === module) {
    process.stdout.write(`${run(process.argv.slice(2))}\n`);
  }
}
