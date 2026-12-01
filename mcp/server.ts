/**
 * Heisenberg's MCP server: hb, for an AI agent.
 *
 *   node mcp/server.ts --config /abs/path/heisenberg.json      (or: hb mcp)
 *
 * MCP over stdio is newline-delimited JSON-RPC 2.0, so this is written out by
 * hand rather than pulling in an SDK: hb has no npm install and no build, and
 * the protocol surface it needs (initialize, ping, tools/list, tools/call) is
 * small. stdout carries protocol messages and nothing else -- one stray line
 * and the client drops the connection -- so every log goes to stderr.
 *
 * Every tool reads through lib/node (the same code the dashboard uses), and
 * every tool that changes something starts one of lib/node's ACTIONS: an hb
 * command, run detached, recorded in the shared Activity log. There is no
 * deploy logic here and no way to build `hb deploy --skip-ci-gate`: waiving
 * the CI gate is a person's decision at a terminal.
 */
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import util from 'node:util';
import {
  ActionError,
  Hb,
  HB_HOME,
  listIncidents,
  publicSettings,
  readIncident,
  run,
  type ActionRecord,
  type ActionType,
  type DeploymentDetail,
  type DeploymentSummary,
  type Overview,
  type ProductionState,
  type RunnersState,
} from '../lib/node/index.ts';

// --- stdout is the protocol's -------------------------------------------------
for (const level of ['log', 'info', 'debug', 'warn', 'error'] as const) {
  console[level] = (...args: unknown[]) => {
    process.stderr.write(`[hb mcp] ${util.format(...args)}\n`);
  };
}
const log = (msg: string): void => {
  process.stderr.write(`[hb mcp] ${msg}\n`);
};

const SUPPORTED_PROTOCOLS = ['2025-06-18', '2025-03-26', '2024-11-05'];
const LATEST_PROTOCOL = '2025-06-18';

function hbVersion(): string {
  try {
    return fs.readFileSync(path.join(HB_HOME, 'VERSION'), 'utf8').trim() || '0.0.0';
  } catch {
    return '0.0.0';
  }
}
const VERSION = hbVersion();

const INSTRUCTIONS = [
  'Heisenberg (hb) hosts this app\'s Dockerised backend on a Mac: blue/green deploys gated on CI, health, warm-up, cutover, smoke and soak, which roll themselves back on failure.',
  'Start with hb_overview. Read before you change: hb_deployment before hb_deploy, hb_incident and hb_job_log after a failure.',
  'Change tools run hb commands as detached actions, shared with the dashboard\'s Activity log; they cannot skip the CI gate and keep running if this server stops.',
  'Confirm with the person before hb_deploy, hb_rollback or hb_offline unless they asked for exactly that. Never edit files in the state directory.',
].join(' ');

// --- Arguments ----------------------------------------------------------------
function configArg(argv: string[]): string {
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--config') return argv[i + 1] ?? '';
    if (argv[i].startsWith('--config=')) return argv[i].slice('--config='.length);
  }
  return '';
}
const CONFIG = (() => {
  const c = configArg(process.argv.slice(2));
  return c ? path.resolve(c) : '';
})();

// --- Loading hb ---------------------------------------------------------------
/** A tool failure the agent should read: becomes a result with isError, never a protocol error. */
class ToolFail extends Error {}

let current: { hb: Hb; mtime: number } | null = null;
let loading: Promise<Hb> | null = null;

function mtimeOf(file: string): number {
  try {
    return fs.statSync(file).mtimeMs;
  } catch {
    return -1;
  }
}

/**
 * The Hb for this manifest, loaded on first use and again whenever the
 * manifest changes, so an edit is picked up without restarting the client. A
 * manifest that does not load is reported from every tool call, and tried
 * again on the next one.
 */
function getHb(): Promise<Hb> {
  if (current && mtimeOf(current.hb.settings.configFile) === current.mtime) return Promise.resolve(current.hb);
  if (!loading) {
    loading = (async () => {
      try {
        const hb = await Hb.load(CONFIG, CONFIG ? path.dirname(CONFIG) : process.cwd());
        current = { hb, mtime: mtimeOf(hb.settings.configFile) };
        return hb;
      } catch (err) {
        current = null;
        throw new ToolFail(
          `Heisenberg could not load its settings${CONFIG ? ` from ${CONFIG}` : ''}:\n${(err as Error).message}\n` +
            'Fix heisenberg.json (check it with: hb config --check). The next tool call loads it again.'
        );
      } finally {
        loading = null;
      }
    })();
  }
  return loading;
}

// --- JSON Schema: declared once, used for tools/list and to validate ----------
type Schema = {
  type?: string | string[];
  description?: string;
  properties?: Record<string, Schema>;
  required?: string[];
  additionalProperties?: boolean;
  items?: Schema;
  enum?: unknown[];
  pattern?: string;
  minimum?: number;
  maximum?: number;
  minLength?: number;
  maxLength?: number;
  default?: unknown;
};

const str = (description: string, extra: Partial<Schema> = {}): Schema => ({ type: 'string', description, ...extra });
const int = (description: string, minimum: number, maximum: number, extra: Partial<Schema> = {}): Schema => ({
  type: 'integer',
  description,
  minimum,
  maximum,
  ...extra,
});
const bool = (description: string, extra: Partial<Schema> = {}): Schema => ({ type: 'boolean', description, ...extra });
const input = (properties: Record<string, Schema> = {}, required: string[] = []): Schema => ({
  type: 'object',
  properties,
  required,
  additionalProperties: false,
});
const output = (properties: Record<string, Schema>, required: string[]): Schema => ({ type: 'object', properties, required });
const ANY_OBJECT: Schema = { type: 'object' };
const ARRAY: Schema = { type: 'array' };
const STRINGS: Schema = { type: 'array', items: { type: 'string' } };

const SHA_PATTERN = '^[0-9a-fA-F]{7,40}$';
const TAG_PATTERN = '^[0-9a-fA-F]{12}$';
const RUN_ID_MAX = Number.MAX_SAFE_INTEGER;

function typeOk(type: string, v: unknown): boolean {
  switch (type) {
    case 'string':
      return typeof v === 'string';
    case 'integer':
      return Number.isSafeInteger(v);
    case 'number':
      return typeof v === 'number' && Number.isFinite(v);
    case 'boolean':
      return typeof v === 'boolean';
    case 'array':
      return Array.isArray(v);
    case 'object':
      return typeof v === 'object' && v !== null && !Array.isArray(v);
    case 'null':
      return v === null;
    default:
      return false;
  }
}

/** The subset of JSON Schema the tool inputs use; returns the first problem, or null. */
function validate(schema: Schema, v: unknown, where: string): string | null {
  if (schema.type) {
    const types = Array.isArray(schema.type) ? schema.type : [schema.type];
    if (!types.some((t) => typeOk(t, v))) return `${where} must be ${types.join(' or ')}`;
  }
  if (schema.enum && !schema.enum.includes(v)) return `${where} must be one of: ${schema.enum.join(', ')}`;
  if (typeof v === 'string') {
    if (schema.minLength !== undefined && v.length < schema.minLength) return `${where} is too short`;
    if (schema.maxLength !== undefined && v.length > schema.maxLength) return `${where} is too long`;
    if (schema.pattern && !new RegExp(schema.pattern).test(v)) return `${where} is not valid (${schema.description ?? schema.pattern})`;
  }
  if (typeof v === 'number') {
    if (schema.minimum !== undefined && v < schema.minimum) return `${where} must be at least ${schema.minimum}`;
    if (schema.maximum !== undefined && v > schema.maximum) return `${where} must be at most ${schema.maximum}`;
  }
  if (typeOk('object', v) && schema.properties) {
    const o = v as Record<string, unknown>;
    for (const k of schema.required ?? []) if (o[k] === undefined) return `${where === 'arguments' ? '' : `${where}.`}${k} is required`;
    for (const [k, val] of Object.entries(o)) {
      const sub = schema.properties[k];
      if (!sub) {
        if (schema.additionalProperties === false) {
          return `unknown argument "${k}" (expected: ${Object.keys(schema.properties).join(', ') || 'none'})`;
        }
        continue;
      }
      const problem = validate(sub, val, where === 'arguments' ? k : `${where}.${k}`);
      if (problem) return problem;
    }
  }
  return null;
}

// --- Tools --------------------------------------------------------------------
type Args = Record<string, unknown>;

interface ToolResult {
  text: string;
  structured: Record<string, unknown>;
}

interface Annotations {
  title: string;
  readOnlyHint: boolean;
  destructiveHint: boolean;
  idempotentHint: boolean;
  openWorldHint: boolean;
}

interface Tool {
  name: string;
  title: string;
  description: string;
  inputSchema: Schema;
  outputSchema: Schema;
  annotations: Annotations;
  run: (args: Args, hb: Hb, signal: AbortSignal) => Promise<ToolResult>;
}

const READ = { readOnlyHint: true, destructiveHint: false, idempotentHint: true };

const MAX_LINE = 2_000;
const clip = (line: string) => (line.length > MAX_LINE ? `${line.slice(0, MAX_LINE)} ... [${line.length - MAX_LINE} more characters]` : line);
const short = (sha: string | null | undefined) => (sha ? sha.slice(0, 7) : '-');
const firstLine = (s: string) => (s || '').split('\n')[0];

function duration(fromIso: string | null, toIso: string | null): string {
  if (!fromIso) return '';
  const ms = (toIso ? Date.parse(toIso) : Date.now()) - Date.parse(fromIso);
  if (!Number.isFinite(ms) || ms < 0) return '';
  const s = Math.round(ms / 1000);
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  return m < 60 ? `${m}m ${s % 60}s` : `${Math.floor(m / 60)}h ${m % 60}m`;
}

function sleep(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve) => {
    if (signal.aborted) return resolve();
    const t = setTimeout(done, ms);
    function done() {
      clearTimeout(t);
      signal.removeEventListener('abort', done);
      resolve();
    }
    signal.addEventListener('abort', done, { once: true });
  });
}

// ---- action plumbing ----
const WAIT_DEFAULT = 60;
const WAIT_MAX = 900;
const ACTION_TAIL = 80;

const waitArg = (what: string) =>
  int(
    `Seconds to wait for the ${what} to finish before returning (0 returns at once). Default ${WAIT_DEFAULT}, at most ${WAIT_MAX}. It keeps running either way; follow it with hb_action.`,
    0,
    WAIT_MAX,
    { default: WAIT_DEFAULT }
  );

const ACTION_OUTPUT = output(
  {
    action: ANY_OBJECT,
    finished: { type: 'boolean' },
    output: STRINGS,
    outputLines: { type: 'integer' },
    next: { type: 'string' },
  },
  ['action', 'finished', 'output', 'outputLines', 'next']
);

async function waitForAction(hb: Hb, id: string, ms: number, signal: AbortSignal): Promise<ActionRecord | null> {
  const until = Date.now() + ms;
  for (;;) {
    const rec = hb.actions.get(id);
    if (!rec || rec.status !== 'running' || Date.now() >= until || signal.aborted) return rec;
    await sleep(Math.min(500, Math.max(0, until - Date.now())), signal);
  }
}

function nextStep(rec: ActionRecord): string {
  if (rec.status === 'running') {
    const how = `Poll hb_action with {"id": "${rec.id}", "waitSeconds": 120} to follow it.`;
    return rec.interruptible ? `Still running. ${how}` : `Still running; it must not be interrupted and continues without this server. ${how}`;
  }
  if (rec.status === 'succeeded') {
    if (rec.type === 'deploy') return 'Deployed and through every gate. hb_production shows it live; hb_logs app shows how it is doing.';
    if (rec.type === 'rollback') return 'Rolled back. The release it left is marked failed, so auto-deploy will not redeploy it; push a fix (or deploy with force once it is fixed).';
    if (rec.type === 'offline') return 'The backend is offline on purpose. hb_online brings it back.';
    return 'Done.';
  }
  if (rec.status === 'lost') return 'The runner for this action died without recording an exit (the Mac restarted?). Check hb_overview and hb_production before doing anything else.';
  if (rec.type === 'deploy') {
    return (
      'The deploy failed. hb already handled it: if the failure came after cutover, traffic was moved back to the previous release, which was still running -- do NOT roll back on top of it. ' +
      `Find out why with hb_deployment {"sha": "${rec.sha ?? ''}"} (failed gate, deploy stages, incidents) and hb_incident. ` +
      'The commit is now marked failed and will not be deployed again without force; fix the cause first (push a fix, or deploy with force only once the cause is gone). ' +
      'If the output says CI is still pending, wait for the check (hb_deployment) and try again; if another deploy holds the lock, wait for it.'
    );
  }
  if (rec.type === 'rollback') return 'The rollback failed. Read the output above, then hb_production and hb_logs app. Do not start or stop containers by hand.';
  return 'It failed; the output above says why.';
}

function actionResult(hb: Hb, rec: ActionRecord, tail: number): ToolResult {
  const all = hb.actions.lines(rec.id).lines.map((l) => clip(l.text));
  const lines = tail > 0 ? all.slice(-tail) : [];
  const took = duration(rec.startedAt, rec.endedAt);
  const status =
    rec.status === 'running'
      ? `still running after ${took || '0s'}`
      : `${rec.status.toUpperCase()}${rec.exitCode !== null ? ` (exit ${rec.exitCode})` : ''}${took ? ` after ${took}` : ''}`;
  const next = nextStep(rec);
  const text = [
    `${rec.label}: ${status}.`,
    `action ${rec.id} (started by ${rec.origin} at ${rec.startedAt}): ${rec.commands.join(' && ')}`,
    lines.length < all.length ? `--- last ${lines.length} of ${all.length} output lines ---` : `--- output (${all.length} lines) ---`,
    ...lines,
    '---',
    next,
  ].join('\n');
  return { text, structured: { action: rec, finished: rec.status !== 'running', output: lines, outputLines: all.length, next } };
}

async function startAction(hb: Hb, type: ActionType, params: Args, waitSeconds: unknown, signal: AbortSignal): Promise<ToolResult> {
  let rec: ActionRecord;
  try {
    rec = hb.actions.start(type, params, 'mcp');
  } catch (err) {
    if (err instanceof ActionError) {
      throw new ToolFail(err.status === 409 ? `${err.message} hb_actions lists what is running; follow it with hb_action.` : err.message);
    }
    throw err;
  }
  const wait = typeof waitSeconds === 'number' ? waitSeconds : WAIT_DEFAULT;
  const done = (await waitForAction(hb, rec.id, wait * 1000, signal)) ?? rec;
  if (done.status !== 'running') hb.invalidate();
  return actionResult(hb, done, ACTION_TAIL);
}

function actionTool(spec: {
  name: string;
  title: string;
  type: ActionType | ((a: Args) => ActionType);
  description: string;
  inputs?: Record<string, Schema>;
  required?: string[];
  params?: (a: Args) => Args;
  hints: Omit<Annotations, 'title'>;
  what: string;
}): Tool {
  return {
    name: spec.name,
    title: spec.title,
    description: spec.description,
    inputSchema: input({ ...(spec.inputs ?? {}), waitSeconds: waitArg(spec.what) }, spec.required ?? []),
    outputSchema: ACTION_OUTPUT,
    annotations: { title: spec.title, ...spec.hints },
    run: (a, hb, signal) =>
      startAction(hb, typeof spec.type === 'function' ? spec.type(a) : spec.type, spec.params ? spec.params(a) : {}, a.waitSeconds, signal),
  };
}

// ---- text summaries ----
function overviewText(o: Overview): string {
  const p = o.production;
  const lines = [
    `${o.app} (${o.domain})`,
    p.currentTag ? `live: ${p.currentTag} on ${p.activeColor}; last good: ${p.lastGoodTag || '-'}` : 'live: nothing deployed yet',
    `auto-deploy: ${p.autodeployPaused ? `paused (${p.autodeployPaused})` : 'on'}; offline on purpose: ${p.offline ? 'yes' : 'no'}; deploy lock: ${p.deployLock ? 'HELD (a deploy or rollback is running)' : 'free'}`,
    `GitHub: ${o.github ? 'configured' : 'not configured (source.githubRepo)'}`,
  ];
  lines.push(o.running.length ? `running now: ${o.running.map((r) => `${r.label} [${r.id}]`).join('; ')}` : 'running now: nothing');
  lines.push(o.alerts.length ? `alerts:\n${o.alerts.map((a) => `  - ${a}`).join('\n')}` : 'alerts: none');
  return lines.join('\n');
}

function productionText(p: ProductionState): string {
  const lines = [
    `${p.app} (${p.domain}), branch ${p.branch}`,
    p.currentTag
      ? `live: ${p.currentTag} on ${p.activeColor}, deployed ${p.deployedAt || '?'}: ${firstLine(p.currentMessage) || '(no message)'}`
      : 'live: nothing deployed yet',
    `previous: ${p.previousTag || '-'}; last good: ${p.lastGoodTag || '-'}; blue: ${p.colorTags.blue || '-'}; green: ${p.colorTags.green || '-'}`,
    `branch tip in the production checkout: ${short(p.branchSha)}${p.branchSha && p.currentSha && p.branchSha !== p.currentSha ? ' (ahead of what is live)' : ''}`,
    `health: ready ${p.health.ready}; public ${p.health.public}`,
    `Docker: ${p.dockerUp ? 'up' : 'NOT ANSWERING'}; watcher: ${p.watcherLoaded ? 'loaded' : 'not loaded'}; auto-deploy: ${p.autodeployPaused ? `paused (${p.autodeployPaused})` : 'on'}; offline: ${p.offline ? 'yes' : 'no'}; deploy lock: ${p.deployLock ? 'held' : 'free'}`,
  ];
  if (p.containers.length) lines.push(`containers:\n${p.containers.map((c) => `  - ${c.service || c.name}: ${c.state} (${c.status}) ${c.image}`).join('\n')}`);
  if (p.images.length) lines.push(`images on disk (rollback targets): ${p.images.map((i) => i.tag).join(', ')}`);
  if (p.failedReleases.length) lines.push(`failed releases:\n${p.failedReleases.slice(0, 10).map((f) => `  - ${f.tag}: ${f.gate} (${f.at})`).join('\n')}`);
  if (p.incidents.length) {
    lines.push(`incidents (newest first; read with hb_incident):\n${p.incidents.slice(0, 10).map((i) => `  - ${i.file}${i.sent ? '' : ' (not on GitHub yet)'}`).join('\n')}`);
  }
  return lines.join('\n');
}

function summaryLine(d: DeploymentSummary): string {
  return `${short(d.sha)} ${d.status}${d.isLive ? ' (LIVE)' : ''} -- ${firstLine(d.message)}${d.statusDetail ? ` [${d.statusDetail}]` : ''}`;
}

const STAGE_LINES = 30;

function trimDetail(d: DeploymentDetail): DeploymentDetail {
  return {
    ...d,
    deploys: d.deploys.map((r) => ({
      ...r,
      stages: r.stages.map((s) => ({ ...s, lines: s.lines.slice(-STAGE_LINES).map(clip) })),
    })),
    jobs: d.jobs.map((j) => ({ ...j, failures: j.failures.slice(0, 20).map((f) => ({ ...f, detail: f.detail.slice(0, 30).map(clip) })) })),
  };
}

function detailText(d: DeploymentDetail): string {
  const s = d.summary;
  const lines = [
    `${s.sha} ${s.status}${s.isLive ? ' (LIVE)' : ''}: ${s.statusDetail}`,
    `"${firstLine(s.message)}" by ${s.author || '?'} at ${s.committedAt ?? '?'}`,
  ];
  if (s.failedGate) lines.push(`failed gate: ${s.failedGate}`);
  if (s.check) lines.push(`CI check: ${s.check.status}${s.check.conclusion ? `, ${s.check.conclusion}` : ''}`);
  lines.push(`image on disk: ${d.imageAvailable ? 'yes' : 'no'}`);
  for (const n of s.notes) lines.push(`note: ${n}`);
  if (d.run) lines.push(`run ${d.run.id} attempt ${d.run.attempt} (${d.run.workflow}, ${d.run.event} on ${d.run.branch}): ${d.run.status}${d.run.conclusion ? `, ${d.run.conclusion}` : ''} ${d.run.url}`);
  if (d.runs.length > 1) lines.push(`other runs for this commit: ${d.runs.filter((r) => r.id !== d.run?.id).map((r) => `${r.id} (${r.workflow}: ${r.conclusion ?? r.status})`).join(', ')}`);
  if (d.jobs.length) {
    lines.push('jobs:');
    for (const j of d.jobs) {
      lines.push(`  - ${j.name} [job ${j.id}]: ${j.status}${j.conclusion ? `, ${j.conclusion}` : ''}${j.runnerName ? ` on ${j.runnerName}` : ''}`);
      for (const f of j.failures.slice(0, 5)) lines.push(`      ${f.kind}: ${f.title}${f.location ? ` (${f.location})` : ''}`);
      if (j.failures.length > 5) lines.push(`      ... ${j.failures.length - 5} more; hb_job_log {"jobId": ${j.id}}`);
    }
  }
  if (d.deploys.length) {
    lines.push('deploy attempts:');
    for (const r of d.deploys) {
      lines.push(`  - ${r.startedAt ?? '?'} ${r.outcome}${r.error ? `: ${r.error}` : ''}${r.actionId ? ` [action ${r.actionId}]` : ''}`);
      lines.push(`      ${r.stages.map((st) => `${st.label} ${st.state}`).join(' > ')}`);
    }
  }
  if (d.incidents.length) lines.push(`incidents: ${d.incidents.map((i) => i.file).join(', ')}`);
  return lines.join('\n');
}

function runnersText(r: RunnersState): string {
  if (!r.enabled) return 'Self-hosted runners are not enabled for this app (runners.enabled in heisenberg.json).';
  const lines = [`runners${r.idleSince ? ` (idle since ${r.idleSince})` : ''}:`];
  for (const x of r.runners) {
    lines.push(
      `  - ${x.name} (${x.kind}): GitHub ${x.githubStatus}${x.busy ? ', busy' : ''}; here: ${x.localState}${x.currentJob ? `; job "${x.currentJob.name}"${x.currentJob.finished ? ` finished ${x.currentJob.result ?? ''}` : ' running'}` : ''}`
    );
  }
  lines.push(r.queue.length ? 'queue:' : 'queue: empty');
  for (const q of r.queue) lines.push(`  - run ${q.id} ${q.workflow} (${short(q.headSha)}): ${q.status}, ${q.ageMinutes} min${q.stale ? ' STALE' : ''}${q.reason ? ` -- ${q.reason}` : ''}`);
  const bad = r.guards.filter((g) => !g.ok);
  lines.push(bad.length ? `guards refusing jobs:\n${bad.map((g) => `  - ${g.label}: ${g.detail}`).join('\n')}` : 'guards: all clear');
  if (r.alerts.length) lines.push(`alerts:\n${r.alerts.map((a) => `  - ${a}`).join('\n')}`);
  return lines.join('\n');
}

function actionLine(r: ActionRecord): string {
  const took = duration(r.startedAt, r.endedAt);
  return `${r.id}: ${r.label} -- ${r.status}${r.exitCode !== null ? ` (exit ${r.exitCode})` : ''}${took ? `, ${took}` : ''}, by ${r.origin}`;
}

// ---- the tool table ----
const TOOLS: Tool[] = [
  {
    name: 'hb_overview',
    title: 'Overview',
    description:
      'Start here. What is live (image tag and colour), whether auto-deploy is paused, whether the backend is offline on purpose, whether a deploy or rollback holds the lock, the actions running now, and alerts (Docker down, production not answering ready, incident reports not filed, CI runs stuck). Read-only.',
    inputSchema: input(),
    outputSchema: output(
      { app: { type: 'string' }, domain: { type: 'string' }, production: ANY_OBJECT, running: ARRAY, alerts: STRINGS, github: { type: 'boolean' } },
      ['app', 'domain', 'production', 'running', 'alerts', 'github']
    ),
    annotations: { title: 'Overview', ...READ, openWorldHint: true },
    run: async (_a, hb) => {
      const o = await hb.overview();
      return { text: overviewText(o), structured: { ...o } };
    },
  },
  {
    name: 'hb_production',
    title: 'Production state',
    description:
      'Production in detail, read from hb\'s state directory, Docker and the health routes: the live tag and commit, the previous and last-good tags, the tag on each colour, ready and public health, containers, the images still on disk (each one a rollback target), releases marked failed and the gate that failed them, incident reports, whether the watcher is loaded and whether the branch is ahead of what is live. Read-only.',
    inputSchema: input(),
    outputSchema: output(
      {
        currentTag: { type: 'string' },
        activeColor: { type: 'string' },
        health: ANY_OBJECT,
        containers: ARRAY,
        images: ARRAY,
        failedReleases: ARRAY,
        incidents: ARRAY,
        dockerUp: { type: 'boolean' },
      },
      ['currentTag', 'activeColor', 'health', 'containers', 'images', 'failedReleases', 'incidents', 'dockerUp']
    ),
    annotations: { title: 'Production state', ...READ, openWorldHint: true },
    run: async (_a, hb) => {
      const p = await hb.production.snapshot();
      return { text: productionText(p), structured: { ...p } };
    },
  },
  {
    name: 'hb_deployments',
    title: 'Recent deployments',
    description:
      'Recent commits on the deploy branch with their CI and deploy status: queued, ci_running, ci_passed, ci_failed, cancelled, deploying, live, superseded, rolled_back, failed or not_deployed, each with a plain-English reason. Use it to find the commit to ship or the one that broke production. Read-only.',
    inputSchema: input({
      limit: int('How many commits to return, newest first. Default 20.', 1, 100, { default: 20 }),
      status: str('Only commits with this status.', {
        enum: ['queued', 'ci_running', 'ci_passed', 'ci_failed', 'cancelled', 'deploying', 'live', 'superseded', 'rolled_back', 'failed', 'not_deployed'],
      }),
    }),
    outputSchema: output({ deployments: ARRAY, total: { type: 'integer' } }, ['deployments', 'total']),
    annotations: { title: 'Recent deployments', ...READ, openWorldHint: true },
    run: async (a, hb) => {
      const all = await hb.deployments.list();
      const matching = a.status ? all.filter((d) => d.status === a.status) : all;
      const shown = matching.slice(0, typeof a.limit === 'number' ? a.limit : 20);
      const text = shown.length
        ? [`${shown.length} of ${matching.length} commit(s)${a.status ? ` with status ${a.status}` : ''}, newest first:`, ...shown.map(summaryLine)].join('\n')
        : 'No commits found.';
      return { text, structured: { deployments: shown, total: matching.length } };
    },
  },
  {
    name: 'hb_deployment',
    title: 'One deployment',
    description:
      'Everything about one commit: its status and why, its GitHub Actions runs and jobs (with the test, type, lint and guard failures hb extracted from failed jobs), every deploy attempt with each gate\'s state, the incidents filed for it, and whether its image is still on disk. Read this BEFORE hb_deploy, and deploy only a commit whose CI passed. For a failed job, read the log with hb_job_log using the job id shown here. Read-only.',
    inputSchema: input(
      {
        sha: str('The commit: 7 to 40 hex characters.', { pattern: SHA_PATTERN }),
        runId: int('A specific GitHub Actions run of this commit (default: the deploy branch\'s run).', 1, RUN_ID_MAX),
        attempt: int('An attempt of that run (default: the latest).', 1, 1000),
      },
      ['sha']
    ),
    outputSchema: output(
      { summary: ANY_OBJECT, runs: ARRAY, run: { type: ['object', 'null'] }, jobs: ARRAY, deploys: ARRAY, incidents: ARRAY, imageAvailable: { type: 'boolean' } },
      ['summary', 'runs', 'run', 'jobs', 'deploys', 'incidents', 'imageAvailable']
    ),
    annotations: { title: 'One deployment', ...READ, openWorldHint: true },
    run: async (a, hb) => {
      const sha = String(a.sha).toLowerCase();
      let d: DeploymentDetail;
      try {
        d = await hb.deployments.detail(sha, a.runId as number | undefined, a.attempt as number | undefined);
      } catch (err) {
        throw new ToolFail(`Could not read commit ${sha}: ${(err as Error).message}`);
      }
      const t = trimDetail(d);
      return { text: detailText(t), structured: { ...t } };
    },
  },
  {
    name: 'hb_job_log',
    title: 'CI job log',
    description:
      'A CI job\'s log, to find why it failed. Logs run to tens of thousands of lines, so this returns the failures hb extracted (tests, type errors, lint, guards, errors, each with its line number) and the last `tail` lines, and says how much it left out. Get job ids from hb_deployment. While a job is still running on one of hb\'s own runners, the live log comes from the runner. Read-only.',
    inputSchema: input(
      {
        jobId: int('The GitHub Actions job id (from hb_deployment).', 1, RUN_ID_MAX),
        tail: int('How many of the last lines to include. Default 200.', 0, 2000, { default: 200 }),
        failuresOnly: bool('Only the extracted failures, no tail. Default false.', { default: false }),
      },
      ['jobId']
    ),
    outputSchema: output(
      {
        jobId: { type: 'integer' },
        source: { type: 'string' },
        live: { type: 'boolean' },
        totalLines: { type: 'integer' },
        failures: ARRAY,
        tail: STRINGS,
        tailStartsAtLine: { type: 'integer' },
        omittedLines: { type: 'integer' },
        cutByGitHubLimit: { type: 'boolean' },
      },
      ['jobId', 'source', 'live', 'totalLines', 'failures', 'tail', 'tailStartsAtLine', 'omittedLines', 'cutByGitHubLimit']
    ),
    annotations: { title: 'CI job log', ...READ, openWorldHint: true },
    run: async (a, hb) => {
      const jobId = a.jobId as number;
      let jl;
      try {
        jl = await hb.deployments.jobLog(jobId);
      } catch (err) {
        throw new ToolFail(`Could not read job ${jobId}: ${(err as Error).message}`);
      }
      const n = a.failuresOnly === true ? 0 : typeof a.tail === 'number' ? a.tail : 200;
      const total = jl.lines.length;
      const tail = n > 0 ? jl.lines.slice(-n).map(clip) : [];
      const start = total - tail.length;
      const failures = jl.failures.slice(0, 50).map((f) => ({ ...f, detail: f.detail.slice(0, 40).map(clip) }));
      const parts = [
        `job ${jobId}: ${total} log lines from ${jl.source}${jl.live ? ' (still running)' : ''}${jl.truncated ? '; only the last 25,000 lines were kept' : ''}.`,
        failures.length ? `${jl.failures.length} failure(s) found${jl.failures.length > failures.length ? `, first ${failures.length} shown` : ''}:` : 'No failures recognised in the log; read the tail.',
      ];
      for (const f of failures) {
        parts.push(`- [${f.kind}] ${f.title}${f.location ? ` (${f.location})` : ''} at line ${f.line + 1}`);
        for (const d of f.detail) parts.push(`    ${d}`);
      }
      if (tail.length) parts.push(`--- last ${tail.length} lines (${start} earlier lines left out) ---`, ...tail);
      else if (total) parts.push(`(${total} log lines left out; pass tail to see the end)`);
      if (jl.source === 'none') parts.push('No log is available yet (GitHub has none for this job, and it is not on one of hb\'s runners).');
      return {
        text: parts.join('\n'),
        structured: { jobId, source: jl.source, live: jl.live, totalLines: total, failures, tail, tailStartsAtLine: start, omittedLines: start, cutByGitHubLimit: jl.truncated },
      };
    },
  },
  {
    name: 'hb_runners',
    title: 'CI runners',
    description:
      'The on-demand self-hosted CI runners: each runner\'s state on GitHub and on this Mac and its current job, the GitHub Actions runs waiting and for how long, the guards that refuse jobs while the Mac is unsafe (low disk, production unhealthy), and alerts. Use it when CI seems stuck or queued. Read-only.',
    inputSchema: input(),
    outputSchema: output(
      { enabled: { type: 'boolean' }, runners: ARRAY, queue: ARRAY, idleSince: { type: ['string', 'null'] }, guards: ARRAY, alerts: STRINGS },
      ['enabled', 'runners', 'queue', 'idleSince', 'guards', 'alerts']
    ),
    annotations: { title: 'CI runners', ...READ, openWorldHint: true },
    run: async (_a, hb) => {
      const r = await hb.runners();
      return { text: runnersText(r), structured: { ...r } };
    },
  },
  {
    name: 'hb_config',
    title: 'Configuration',
    description:
      'The settings hb resolved for this app (environment over heisenberg.json over defaults), the manifest\'s path, and where the state directory, production checkout and logs live. To change a setting, edit heisenberg.json -- never the state directory -- and check it with `hb config --check`. Secrets live in a separate file that this server never reads, and never belong in heisenberg.json. Read-only.',
    inputSchema: input(),
    outputSchema: output(
      {
        manifest: { type: 'string' },
        version: { type: 'string' },
        app: { type: 'string' },
        domain: { type: 'string' },
        branch: { type: 'string' },
        githubRepo: { type: 'string' },
        ciRequired: { type: 'boolean' },
        ciCheck: { type: 'string' },
        paths: ANY_OBJECT,
        settings: ANY_OBJECT,
      },
      ['manifest', 'version', 'app', 'domain', 'branch', 'githubRepo', 'ciRequired', 'ciCheck', 'paths', 'settings']
    ),
    annotations: { title: 'Configuration', ...READ, openWorldHint: false },
    run: async (_a, hb) => {
      const s = hb.settings;
      const raw = s.raw;
      const paths = {
        root: s.root,
        state: s.state,
        productionCheckout: s.repo,
        logs: s.logDir,
        rendered: raw.HB_RENDERED ?? '',
        secretsFile: raw.HB_ENV_FILE ?? '',
        actions: hb.actions.dir,
      };
      const text = [
        `manifest: ${s.configFile}`,
        `hb ${s.version} at ${s.home}`,
        `app ${s.app}, domain ${s.domain}, branch ${s.branch}, GitHub ${s.githubRepo || '(not set: source.githubRepo)'}`,
        `CI gate: ${s.ciRequired ? `required, check "${s.ciCheck}"` : 'off (ci.required is false)'}`,
        `ports: gateway ${raw.HB_GATEWAY_PORT ?? '?'}, admin ${s.adminPort}, dashboard ${s.dashPort}`,
        `runners: ${s.runners.enabled ? `on (${s.runners.count})` : 'off'}`,
        `state directory: ${s.state} (written only by hb; never edit it)`,
        `production checkout: ${s.repo}`,
        `logs: ${s.logDir}`,
        `secrets file: ${paths.secretsFile} (not read by this server)`,
        `Every setting, by variable name, is in structuredContent.settings. To change one, edit ${s.configFile} and run: hb config --check`,
      ].join('\n');
      return {
        text,
        structured: {
          manifest: s.configFile,
          version: s.version,
          app: s.app,
          domain: s.domain,
          branch: s.branch,
          githubRepo: s.githubRepo,
          ciRequired: s.ciRequired,
          ciCheck: s.ciCheck,
          paths,
          settings: publicSettings(s),
        },
      };
    },
  },
  {
    name: 'hb_incident',
    title: 'Incident reports',
    description:
      'Without `file`, lists the incident reports, newest first. With `file`, returns one report: which gate failed, whether production was touched, what it rolled back to, and the last log lines (secrets masked). Read it before deciding whether to fix forward or roll back. Read-only.',
    inputSchema: input({
      file: str('A report\'s file name, as listed (like 20260101T120000Z-soak-0123456789ab.md).', { pattern: '^[A-Za-z0-9._-]+\\.md$', maxLength: 200 }),
      limit: int('How many reports to list when no file is given. Default 20.', 1, 200, { default: 20 }),
    }),
    outputSchema: output({ incidents: ARRAY, file: { type: 'string' }, content: { type: 'string' } }, ['incidents']),
    annotations: { title: 'Incident reports', ...READ, openWorldHint: false },
    run: async (a, hb) => {
      const all = listIncidents(hb.settings.state);
      if (typeof a.file === 'string') {
        const content = readIncident(hb.settings.state, a.file);
        if (content === null) throw new ToolFail(`No incident report named ${a.file}. Call hb_incident without a file to list them.`);
        return { text: content, structured: { incidents: all.filter((i) => i.file === a.file), file: a.file, content } };
      }
      const shown = all.slice(0, typeof a.limit === 'number' ? a.limit : 20);
      const text = shown.length
        ? [`${all.length} incident report(s), newest first:`, ...shown.map((i) => `- ${i.file}: ${i.stage} gate, tag ${i.tag || '-'}, ${i.at}${i.sent ? '' : ' (not on GitHub yet)'}`)].join('\n')
        : 'No incident reports.';
      return { text, structured: { incidents: shown } };
    },
  },
  {
    name: 'hb_actions',
    title: 'Recent actions',
    description:
      'Recent actions, newest first: the hb commands started from the dashboard or by an agent through this server, with status, who started them and exit code. This is the dashboard\'s Activity log. Read-only.',
    inputSchema: input({ limit: int('How many. Default 20.', 1, 100, { default: 20 }) }),
    outputSchema: output({ actions: ARRAY }, ['actions']),
    annotations: { title: 'Recent actions', ...READ, openWorldHint: false },
    run: async (a, hb) => {
      const list = hb.actions.list(typeof a.limit === 'number' ? a.limit : 20);
      return { text: list.length ? list.map(actionLine).join('\n') : 'No actions yet.', structured: { actions: list } };
    },
  },
  {
    name: 'hb_action',
    title: 'One action',
    description:
      'One action\'s record and the last lines of its output. Pass waitSeconds to wait for a running action to end (at most 900). Use it to follow a deploy or rollback that was still running when its tool returned. Read-only.',
    inputSchema: input(
      {
        id: str('The action id (from hb_actions or the tool that started it).', { pattern: '^[A-Za-z0-9_-]+$', maxLength: 120 }),
        waitSeconds: int('Seconds to wait for it to end. Default 0 (answer at once).', 0, WAIT_MAX, { default: 0 }),
        tail: int(`How many of the last output lines to include. Default ${ACTION_TAIL}.`, 0, 2000, { default: ACTION_TAIL }),
      },
      ['id']
    ),
    outputSchema: ACTION_OUTPUT,
    annotations: { title: 'One action', ...READ, openWorldHint: false },
    run: async (a, hb, signal) => {
      const id = String(a.id);
      if (!hb.actions.get(id)) throw new ToolFail(`No action ${id}. hb_actions lists them.`);
      const rec = (await waitForAction(hb, id, (typeof a.waitSeconds === 'number' ? a.waitSeconds : 0) * 1000, signal)) ?? hb.actions.get(id);
      if (!rec) throw new ToolFail(`No action ${id}.`);
      if (rec.status !== 'running') hb.invalidate();
      return actionResult(hb, rec, typeof a.tail === 'number' ? a.tail : ACTION_TAIL);
    },
  },
  {
    name: 'hb_logs',
    title: 'Service logs',
    description:
      'The last lines of a service\'s logs via `hb logs`: app (the colour serving traffic), gateway (nginx, one JSON line per request) or redis. Narrow it with since (like 10m, 2h, or an ISO time). Read-only.',
    inputSchema: input(
      {
        service: str('Which service.', { enum: ['app', 'gateway', 'redis'] }),
        tail: int('How many of the last lines. Default 200.', 1, 5000, { default: 200 }),
        since: str('Only lines since then: a duration such as 30s, 10m or 2h, or an ISO time such as 2026-01-31T12:00:00Z.', {
          pattern: '^([0-9]{1,5}[smh]|[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|[+-][0-9]{2}:[0-9]{2})?)?)$',
        }),
      },
      ['service']
    ),
    outputSchema: output({ service: { type: 'string' }, lines: STRINGS, exitCode: { type: ['integer', 'null'] } }, ['service', 'lines', 'exitCode']),
    annotations: { title: 'Service logs', ...READ, openWorldHint: false },
    run: async (a, hb) => {
      const s = hb.settings;
      const tail = typeof a.tail === 'number' ? a.tail : 200;
      const args = ['--config', s.configFile, 'logs', String(a.service), '--tail', String(tail)];
      if (typeof a.since === 'string') args.push('--since', a.since);
      const res = await run(s.bin, args, { timeoutMs: 30_000, cwd: path.dirname(s.configFile), maxBuffer: 64 * 1024 * 1024 });
      if (!res.ok) {
        const why = (res.stderr || res.stdout).trim().split('\n').slice(-10).join('\n');
        throw new ToolFail(`hb logs ${a.service} failed${res.code === null ? ' (timed out after 30s)' : ` (exit ${res.code})`}:\n${why}`);
      }
      const lines = res.stdout.split('\n').filter((l, i, all) => l || i < all.length - 1).slice(-tail).map(clip);
      return {
        text: lines.length ? lines.join('\n') : `No ${a.service} log lines${a.since ? ` since ${a.since}` : ''}.`,
        structured: { service: a.service, lines, exitCode: res.code },
      };
    },
  },

  // ---- tools that change something: each is one action ----
  actionTool({
    name: 'hb_deploy',
    title: 'Deploy a commit',
    type: 'deploy',
    what: 'deploy',
    description:
      'Ship a commit to production through every gate: env policy, CI (the required check must have passed on this exact commit -- this tool can never skip that gate), build or reuse CI\'s image, health, warm-up, cutover, smoke and soak. ' +
      'If a gate after cutover fails, hb moves traffic back to the previous release by itself and files an incident: a failed deploy needs no rollback. ' +
      'Before calling it: read hb_deployment for the commit and check its CI passed, and confirm with the person unless they asked for this deploy. ' +
      '`force` deploys a commit marked failed (or one older than what is live); use it only once the cause of that failure is fixed, never to retry blindly. ' +
      'A deploy takes minutes; this waits up to waitSeconds and then returns, and you follow it with hb_action. One deploy, rollback or downtime change runs at a time.',
    inputs: {
      sha: str('The commit to deploy: 7 to 40 hex characters.', { pattern: SHA_PATTERN }),
      force: bool('Deploy even though the commit is marked failed or is older than what is live. Only after the cause was fixed.', { default: false }),
    },
    required: ['sha'],
    params: (a) => ({ sha: String(a.sha).toLowerCase(), force: a.force === true }),
    hints: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_rollback',
    title: 'Roll back',
    type: 'rollback',
    what: 'rollback',
    description:
      'Put the previous release back live in seconds, with no rebuild -- or a given 12-character image tag still on disk (hb_production lists them). The release it leaves is marked failed so auto-deploy does not put it straight back. ' +
      'When production is unhealthy after a release, this is the first thing to reach for. It is not needed after a failed deploy, which already moved itself back. Confirm with the person unless they asked for it.',
    inputs: { tag: str('The image tag to go back to: 12 hex characters. Default: the previous release.', { pattern: TAG_PATTERN }) },
    params: (a) => (typeof a.tag === 'string' ? { tag: a.tag.toLowerCase() } : {}),
    hints: { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_autodeploy',
    title: 'Pause or resume auto-deploy',
    type: (a) => (a.state === 'pause' ? 'autodeploy-pause' : 'autodeploy-resume'),
    what: 'change',
    description:
      'pause stops the watcher deploying new pushes (deploying by hand still works); resume lets it deploy again. Pause while you investigate an incident so a new push does not land on top of it, and say so to the person.',
    inputs: { state: str('pause or resume.', { enum: ['pause', 'resume'] }) },
    required: ['state'],
    hints: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  }),
  actionTool({
    name: 'hb_offline',
    title: 'Take the backend offline',
    type: 'offline',
    what: 'change',
    description:
      'Planned downtime (hb pause): stops the tunnel so the domain no longer reaches this Mac, and the watcher stops deploying; with the edge Worker, visitors get a clean 503. The site is DOWN until hb_online. Only when the person asked for downtime.',
    hints: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_online',
    title: 'Bring the backend online',
    type: 'online',
    what: 'change',
    description: 'Ends planned downtime (hb resume): starts the tunnel again so the domain reaches the app.',
    hints: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_runners_up',
    title: 'Start the CI runners',
    type: 'runners-up',
    what: 'change',
    description:
      'Start the self-hosted CI runners now rather than waiting for the watcher to. Use it when runs sit queued and hb_runners shows no runner online and no guard refusing.',
    hints: { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_runners_down',
    title: 'Stop the CI runners',
    type: 'runners-down',
    what: 'change',
    description: 'Stop the self-hosted CI runners now. A job running on them stops too, and fails.',
    hints: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_ci_rerun_failed',
    title: 'Re-run failed CI jobs',
    type: 'run-rerun-failed',
    what: 're-run request',
    description:
      'Re-run the failed jobs of a GitHub Actions run (gh run rerun --failed). Use it for a flaky or infrastructure failure, after reading the log with hb_job_log; a real test failure needs a fix pushed instead.',
    inputs: { runId: int('The workflow run id (from hb_deployment or hb_runners).', 1, RUN_ID_MAX) },
    required: ['runId'],
    params: (a) => ({ runId: a.runId }),
    hints: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_ci_cancel',
    title: 'Cancel a CI run',
    type: 'run-cancel',
    what: 'cancel request',
    description: 'Cancel a GitHub Actions run (gh run cancel), for example a superseded run holding the runners.',
    inputs: { runId: int('The workflow run id (from hb_deployment or hb_runners).', 1, RUN_ID_MAX) },
    required: ['runId'],
    params: (a) => ({ runId: a.runId }),
    hints: { readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_verify',
    title: 'Verify the whole path',
    type: 'verify',
    what: 'check',
    description:
      'Check the whole path from the internet to the app (hb verify): DNS, Cloudflare, the tunnel, the gateway and the app; local:true checks only this Mac. Changes nothing; runs as an action so it shows in the Activity log.',
    inputs: { local: bool('Only the checks on this Mac. Default false.', { default: false }) },
    params: (a) => (a.local === true ? { local: true } : {}),
    hints: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_doctor',
    title: 'Doctor',
    type: 'doctor',
    what: 'check',
    description: 'Check this Mac is ready to host the backend (hb doctor): Docker and its VM, disk, tools, ports, power, tunnel. Changes nothing.',
    hints: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true },
  }),
  actionTool({
    name: 'hb_status',
    title: 'Production status',
    type: 'status',
    what: 'check',
    description: 'hb status --public, as hb prints it: what is live, whether it is healthy through the gateway and publicly, and whether it matches git. Changes nothing.',
    hints: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true },
  }),
];

const TOOLS_BY_NAME = new Map(TOOLS.map((t) => [t.name, t]));

// --- JSON-RPC -----------------------------------------------------------------
type Id = string | number;
interface RpcError {
  code: number;
  message: string;
  data?: unknown;
}
class RpcFail extends Error {
  readonly code: number;
  constructor(code: number, message: string) {
    super(message);
    this.code = code;
  }
}

const PARSE_ERROR = -32700;
const INVALID_REQUEST = -32600;
const METHOD_NOT_FOUND = -32601;
const INVALID_PARAMS = -32602;
const INTERNAL_ERROR = -32603;

let stdoutOpen = true;
process.stdout.on('error', () => {
  stdoutOpen = false;
});

function send(msg: unknown): void {
  if (stdoutOpen) process.stdout.write(`${JSON.stringify(msg)}\n`);
}
const reply = (id: Id | null, result: unknown) => ({ jsonrpc: '2.0', id, result });
const replyError = (id: Id | null, error: RpcError) => ({ jsonrpc: '2.0', id, error });

const inFlight = new Map<Id, AbortController>();

function isId(v: unknown): v is Id {
  return typeof v === 'string' || (typeof v === 'number' && Number.isFinite(v));
}

async function callTool(params: Record<string, unknown>, signal: AbortSignal): Promise<unknown> {
  const name = params.name;
  if (typeof name !== 'string') throw new RpcFail(INVALID_PARAMS, 'tools/call needs a tool name');
  const tool = TOOLS_BY_NAME.get(name);
  if (!tool) throw new RpcFail(INVALID_PARAMS, `Unknown tool: ${name}`);
  const args = params.arguments ?? {};
  const fail = (text: string) => ({ content: [{ type: 'text', text }], isError: true });
  const problem = validate(tool.inputSchema, args, 'arguments');
  if (problem) return fail(`Invalid arguments for ${name}: ${problem}.`);
  try {
    const hb = await getHb();
    const r = await tool.run(args as Args, hb, signal);
    return { content: [{ type: 'text', text: r.text }], structuredContent: r.structured, isError: false };
  } catch (err) {
    if (err instanceof ToolFail) return fail(err.message);
    log(`${name} failed: ${(err as Error).stack ?? err}`);
    return fail(`${name} failed: ${(err as Error).message}`);
  }
}

async function handleRequest(method: string, params: Record<string, unknown>, signal: AbortSignal): Promise<unknown> {
  switch (method) {
    case 'initialize': {
      const asked = params.protocolVersion;
      const protocolVersion = typeof asked === 'string' && SUPPORTED_PROTOCOLS.includes(asked) ? asked : LATEST_PROTOCOL;
      return {
        protocolVersion,
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: 'heisenberg', title: 'Heisenberg', version: VERSION },
        instructions: INSTRUCTIONS,
      };
    }
    case 'ping':
      return {};
    case 'tools/list':
      return {
        tools: TOOLS.map((t) => ({
          name: t.name,
          title: t.title,
          description: t.description,
          inputSchema: t.inputSchema,
          outputSchema: t.outputSchema,
          annotations: t.annotations,
        })),
      };
    case 'tools/call':
      return callTool(params, signal);
    default:
      throw new RpcFail(METHOD_NOT_FOUND, `Method not found: ${method}`);
  }
}

function handleNotification(method: string, params: Record<string, unknown>): void {
  if (method === 'notifications/cancelled' && isId(params.requestId)) inFlight.get(params.requestId)?.abort();
  // notifications/initialized and anything else: nothing to do, and never a reply.
}

/** One message; resolves to its reply, or null for a notification. */
async function handleMessage(msg: unknown): Promise<unknown | null> {
  if (typeof msg !== 'object' || msg === null || Array.isArray(msg)) {
    return replyError(null, { code: INVALID_REQUEST, message: 'Invalid Request: expected a JSON-RPC object' });
  }
  const m = msg as Record<string, unknown>;
  const hasId = Object.hasOwn(m, 'id');
  const id = hasId && isId(m.id) ? m.id : null;
  if (m.jsonrpc !== '2.0' || typeof m.method !== 'string' || (hasId && !isId(m.id))) {
    // A response from the client (we never send requests), or something malformed.
    if (!Object.hasOwn(m, 'method') && (Object.hasOwn(m, 'result') || Object.hasOwn(m, 'error'))) return null;
    return replyError(id, { code: INVALID_REQUEST, message: 'Invalid Request: need jsonrpc "2.0", a string method and a string or number id' });
  }
  if (m.params !== undefined && (typeof m.params !== 'object' || m.params === null || Array.isArray(m.params))) {
    return hasId ? replyError(id, { code: INVALID_PARAMS, message: 'Invalid params: expected an object' }) : null;
  }
  const params = (m.params ?? {}) as Record<string, unknown>;
  if (!hasId) {
    handleNotification(m.method, params);
    return null;
  }
  const rid = m.id as Id;
  const ctl = new AbortController();
  inFlight.set(rid, ctl);
  try {
    const result = await handleRequest(m.method, params, ctl.signal);
    return ctl.signal.aborted && !closing ? null : reply(rid, result);
  } catch (err) {
    if (err instanceof RpcFail) return replyError(rid, { code: err.code, message: err.message });
    log(`${m.method} failed: ${(err as Error).stack ?? err}`);
    return replyError(rid, { code: INTERNAL_ERROR, message: (err as Error).message });
  } finally {
    inFlight.delete(rid);
  }
}

async function handleLine(line: string): Promise<void> {
  if (!line.trim()) return;
  let msg: unknown;
  try {
    msg = JSON.parse(line);
  } catch {
    send(replyError(null, { code: PARSE_ERROR, message: 'Parse error: not valid JSON' }));
    return;
  }
  if (Array.isArray(msg)) {
    // Batches (protocol 2025-03-26 allowed them).
    if (!msg.length) return send(replyError(null, { code: INVALID_REQUEST, message: 'Invalid Request: empty batch' }));
    const replies = (await Promise.all(msg.map(handleMessage))).filter((r) => r !== null);
    if (replies.length) send(replies);
    return;
  }
  const r = await handleMessage(msg);
  if (r !== null) send(r);
}

// --- Main ---------------------------------------------------------------------
let closing = false;
const pending = new Set<Promise<void>>();

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity, terminal: false });
rl.on('line', (line) => {
  const p = handleLine(line).catch((err) => log(`unhandled: ${(err as Error).stack ?? err}`));
  pending.add(p);
  p.finally(() => pending.delete(p));
});
rl.on('close', async () => {
  // The client went away. Answer what can still be answered quickly, stop
  // waiting on actions (they run on without us), and leave.
  closing = true;
  for (const ctl of inFlight.values()) ctl.abort();
  await Promise.allSettled([...pending]);
  process.exit(0);
});
process.on('SIGTERM', () => process.exit(0));
process.on('SIGINT', () => process.exit(0));

log(`Heisenberg ${VERSION} MCP server on stdio${CONFIG ? ` for ${CONFIG}` : ''}`);
// Load the settings now, so the first tool call does not wait for hb config.
getHb().then(
  (hb) => log(`loaded ${hb.settings.app} (${hb.settings.configFile})`),
  (err) => log((err as Error).message)
);
