// node --test tests/node/
//
// The Node core's parsers and rules, without Docker, GitHub or a deploy.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { ACTIONS, cleanParams, ActionError } from '../../lib/node/actions.ts';
import { buildStages, parseWatchLog, splitSections, DEPLOY_STAGES } from '../../lib/node/deploylog.ts';
import { extractFailures } from '../../lib/node/failures.ts';
import { settingsFrom } from '../../lib/node/hb.ts';
import { failedReleases, listIncidents, readIncident } from '../../lib/node/state.ts';
import { runnerLocations } from '../../lib/node/diag.ts';

const settings = (extra: Record<string, string> = {}) =>
  settingsFrom({
    HB_HOME: '/opt/hb',
    HB_CONFIG_FILE: '/srv/app/heisenberg.json',
    HB_APP_NAME: 'shop',
    HB_SERVER_NAME: 'api.shop.example',
    HB_ROOT: '/tmp/hb-root',
    HB_STATE: '/tmp/hb-root/state',
    HB_GITHUB_REPO: 'acme/shop',
    HB_RUNNERS: 'on',
    HB_RUNNERS_COUNT: '2',
    HB_RUNNERS_NAME: 'shop-mac',
    HB_RUNNERS_MACOS: 'on',
    HB_RUNNERS_MACOS_DIR: '/tmp/hb-root/runner-macos',
    ...extra,
  });

// --- hb deploy's output ---------------------------------------------------------

const DEPLOY_OK = [
  '==> Preflight',
  '    docker is up',
  '==> Resolving main',
  '==> CI gate',
  '    "test" on 0123456789ab: success',
  '==> Checking out 0123456789ab',
  '==> Rendering the stack',
  '==> Using the image CI tested',
  '==> Starting 0123456789ab as green (no traffic yet)',
  '==> Health',
  '==> Warm-up',
  '==> Cutover: blue -> green',
  '==> Smoke test',
  '==> Soak (60s)',
  '==> Standing down blue',
  '==> Pruning old images',
  '==> Deployed',
];

test('every hb deploy heading maps to a stage, in order', () => {
  const sections = splitSections(DEPLOY_OK.map((text, i) => ({ t: 1000 * i, text })));
  const { stages, outcome, error } = buildStages(sections, true, 99_000);
  assert.equal(outcome, 'succeeded');
  assert.equal(error, null);
  const keyed = stages.filter((s) => DEPLOY_STAGES.some((d) => d.key === s.key));
  assert.equal(keyed.length, DEPLOY_STAGES.length);
  assert.ok(keyed.every((s) => s.state === 'done'), keyed.map((s) => `${s.key}:${s.state}`).join(' '));
  assert.equal(stages.find((s) => s.key === 'health')?.completedAt, new Date(10_000).toISOString());
});

test('the headings in deploy.sh are the ones the parser knows', () => {
  const src = fs.readFileSync(new URL('../../lib/commands/deploy.sh', import.meta.url), 'utf8');
  const headings = [...src.matchAll(/hb_step "([^"]+)"/g)].map((m) => m[1].replace(/\$\{[^}]+\}/g, 'x'));
  const known = /^(Preflight|Resolving |CI gate|Checking out |Rendering the stack|Using the image CI tested|Building |Build skipped|Starting x as x|Health|Warm-up|Cutover|Smoke test|Soak|Standing down|Pruning|Deployed|Already live|Nothing to revert|Reverting to )/;
  for (const h of headings) assert.match(h, known, `hb_step "${h}" is not parsed into a stage`);
});

test('a failed smoke test marks that stage and what was never reached', () => {
  const lines = [...DEPLOY_OK.slice(0, 13), '    smoke: 502', '', 'error: 0123456789ab failed at the smoke gate', '==> Reverting to fedcba987654'];
  const { stages, outcome, error } = buildStages(splitSections(lines.map((text) => ({ t: null, text }))), true, null);
  assert.equal(outcome, 'failed');
  assert.equal(error, '0123456789ab failed at the smoke gate');
  assert.equal(stages.find((s) => s.key === 'smoke')?.state, 'failed');
  assert.equal(stages.find((s) => s.key === 'soak')?.state, 'pending');
  assert.equal(stages.find((s) => s.key === 'revert')?.state, 'failed');
});

test('a deploy still running shows its current stage as running', () => {
  const { stages, outcome } = buildStages(splitSections(DEPLOY_OK.slice(0, 10).map((text) => ({ t: null, text }))), false, null);
  assert.equal(outcome, 'running');
  assert.equal(stages.find((s) => s.key === 'health')?.state, 'running');
});

test('ANSI colour from a terminal run does not hide headings', () => {
  const sections = splitSections([{ t: null, text: '\x1b[32m==>\x1b[0m \x1b[1mPreflight\x1b[0m' }]);
  assert.equal(sections[0].title, 'Preflight');
});

// --- The watcher's log ----------------------------------------------------------

test('watch.log deploys are read with their outcome and times', () => {
  const log = [
    '[2026-12-01T10:00:00Z] up to date (fedcba987654)',
    '[2026-12-01T10:02:00Z] new commit 0123456789ab on main; settling for 60s',
    '[2026-12-01T10:03:00Z] deploying 0123456789ab',
    ...DEPLOY_OK.map((l, i) => `[2026-12-01T10:03:${String(10 + i).padStart(2, '0')}Z] ${l}`),
    '[2026-12-01T10:05:00Z] deploy of 0123456789ab finished',
    '[2026-12-01T11:00:00Z] deploying 1111111111aa',
    '[2026-12-01T11:00:01Z] ==> Preflight',
    '[2026-12-01T11:00:02Z] ==> CI gate',
    '[2026-12-01T11:00:03Z] deploy of 1111111111aa failed (exit 1); see the incident report',
    '[2026-12-01T12:00:00Z] deploying 2222222222bb',
    '[2026-12-01T12:00:01Z] CI not finished for 2222222222bb; next poll',
  ].join('\n');
  const records = parseWatchLog(log);
  assert.deepEqual(records.map((r) => [r.tag, r.outcome]), [
    ['0123456789ab', 'succeeded'],
    ['1111111111aa', 'failed'],
    ['2222222222bb', 'ci-pending'],
  ]);
  assert.equal(records[0].startedAt, '2026-12-01T10:03:00.000Z');
  assert.equal(records[0].completedAt, '2026-12-01T10:05:00.000Z');
  assert.equal(records[0].stages.find((s) => s.key === 'preflight')?.startedAt, '2026-12-01T10:03:10.000Z');
});

// --- Failures in CI logs ----------------------------------------------------------

test('failing tests, type errors and host-guard refusals are pulled out of a job log', () => {
  const log = [
    '2026-12-01T10:00:00.0000000Z not ok 3 - charges the card once',
    '  ---',
    "  location: '/home/runner/_work/shop/shop/test/pay.test.ts:12:3'",
    '  error: |-',
    '    Expected values to be strictly equal:',
    '    2 !== 1',
    '  ...',
    'src/pay.ts(4,10): error TS2322: Type string is not assignable to type number.',
    '::error::host guard: only 3 GB free on the Mac; want 25',
    '##[error]Process completed with exit code 1.',
  ];
  const f = extractFailures(log);
  assert.equal(f[0].kind, 'test');
  assert.equal(f[0].title, 'charges the card once');
  assert.equal(f[0].location, 'test/pay.test.ts:12:3');
  assert.deepEqual(f[0].detail, ['Expected values to be strictly equal:', '2 !== 1']);
  assert.equal(f[1].kind, 'typecheck');
  assert.equal(f[2].kind, 'guard');
  assert.ok(!f.some((x) => /Process completed/.test(x.title)), 'the generic exit line adds nothing once the cause is known');
});

// --- State files -------------------------------------------------------------------

test('incidents are listed by hb\'s file names, and only listed files can be read', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'hb-state-'));
  fs.mkdirSync(path.join(dir, 'incidents', 'pending'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'incidents', '20261201T100000Z-smoke-0123456789ab.md'), '# smoke');
  fs.writeFileSync(path.join(dir, 'incidents', '20261201T110000Z-fetch-none.md'), '# fetch');
  fs.writeFileSync(path.join(dir, 'incidents', 'pending', '20261201T110000Z-fetch-none.md'), '# fetch');
  fs.writeFileSync(path.join(dir, 'secret.md'), 'no');
  fs.mkdirSync(path.join(dir, 'failed-releases'));
  fs.writeFileSync(path.join(dir, 'failed-releases', '0123456789ab'), 'smoke\n');

  const list = listIncidents(dir);
  assert.deepEqual(list.map((i) => [i.stage, i.tag, i.sent]), [
    ['fetch', '', false],
    ['smoke', '0123456789ab', true],
  ]);
  assert.equal(readIncident(dir, '20261201T100000Z-smoke-0123456789ab.md'), '# smoke');
  assert.equal(readIncident(dir, '../secret.md'), null);
  assert.equal(failedReleases(dir).get('0123456789ab')?.gate, 'smoke');
});

// --- Actions -----------------------------------------------------------------------

test('every action is an hb command (or gh, for CI) against the same manifest', () => {
  const s = settings();
  for (const [type, def] of Object.entries(ACTIONS)) {
    let steps;
    try {
      steps = def.steps({ sha: '0123456', tag: '0123456789ab', runId: 5 }, s);
    } catch {
      continue;
    }
    for (const st of steps) {
      if (st.cmd === 'gh') assert.ok(st.args.includes('acme/shop'), type);
      else {
        assert.equal(st.cmd, '/opt/hb/bin/hb', type);
        assert.deepEqual(st.args.slice(0, 2), ['--config', '/srv/app/heisenberg.json'], type);
      }
    }
  }
});

test('no request can produce --skip-ci-gate', () => {
  const s = settings();
  const raw = { sha: '0123456', force: true, skipCiGate: true, 'skip-ci-gate': true, args: ['--skip-ci-gate'], tag: '--skip-ci-gate' };
  for (const type of Object.keys(ACTIONS) as (keyof typeof ACTIONS)[]) {
    let steps;
    try {
      steps = ACTIONS[type].steps(cleanParams(type, raw), s);
    } catch {
      continue;
    }
    assert.ok(!JSON.stringify(steps).includes('skip-ci-gate'), type);
  }
});

test('arguments are validated', () => {
  const s = settings();
  assert.throws(() => ACTIONS.deploy.steps(cleanParams('deploy', { sha: 'main; rm -rf /' }), s), ActionError);
  assert.throws(() => ACTIONS.rollback.steps(cleanParams('rollback', { tag: '../x' }), s), ActionError);
  assert.throws(() => ACTIONS['run-cancel'].steps(cleanParams('run-cancel', { runId: -1 }), s), ActionError);
  assert.throws(() => ACTIONS['run-cancel'].steps(cleanParams('run-cancel', { runId: 1 }), settings({ HB_GITHUB_REPO: '' })), ActionError);
  assert.deepEqual(cleanParams('status', { sha: '0123456', force: true }), {});
});

test('deploys and rollbacks can never be interrupted', () => {
  for (const t of ['deploy', 'rollback', 'offline', 'online', 'runners-up', 'runners-down'] as const) {
    assert.equal(ACTIONS[t].interruptible, false, t);
  }
});

// --- Runners -------------------------------------------------------------------------

test('runner names and containers follow hb runners', () => {
  assert.deepEqual(
    runnerLocations(settings()).map((r) => [r.kind, r.githubName, r.container]),
    [
      ['linux', 'shop-mac-1', 'hb-shop-runner-1'],
      ['linux', 'shop-mac-2', 'hb-shop-runner-2'],
      ['macos', 'shop-mac-native', null],
    ]
  );
});

test('settings shown to people or agents have credentials masked', async () => {
  const { publicSettings } = await import('../../lib/node/hb.ts');
  const s = settings({
    HB_SMOKE_CMD: 'curl -H "Authorization: Bearer abcdefghijklmnop" https://u:hunter22@x.example/ API_TOKEN=xyz123',
  });
  const out = publicSettings(s).HB_SMOKE_CMD;
  for (const secret of ['abcdefghijklmnop', 'hunter22', 'xyz123']) assert.ok(!out.includes(secret), out);
  assert.equal(publicSettings(s).HB_APP_NAME, 'shop');
});
