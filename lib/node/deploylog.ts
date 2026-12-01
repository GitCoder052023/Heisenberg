import type { DeployRecord, Stage, StageState } from './types.ts';
import { stripAnsi } from './exec.ts';

/**
 * Reads hb deploy's output back into stages. hb prints `==> <step>` before
 * each step (hb_step in lib/core.sh), so the headings ARE the timeline:
 * nothing here guesses what a step means beyond giving it a stable key.
 */

export interface LogLine {
  /** Epoch ms, or null when the source has no time for the line. */
  t: number | null;
  text: string;
}

export interface Section {
  title: string;
  startT: number | null;
  lines: string[];
}

const HEADER = /^==>\s+(.+?)\s*$/;

export function splitSections(lines: LogLine[]): Section[] {
  const sections: Section[] = [];
  let current: Section | null = null;
  for (const raw of lines) {
    const text = stripAnsi(raw.text).replace(/\s+$/, '');
    const header = HEADER.exec(text.trim());
    if (header) {
      current = { title: header[1], startT: raw.t, lines: [] };
      sections.push(current);
      continue;
    }
    if (!current) {
      if (!text.trim()) continue;
      current = { title: '', startT: raw.t, lines: [] };
      sections.push(current);
    }
    current.lines.push(text);
  }
  for (const s of sections) {
    while (s.lines.length && !s.lines[s.lines.length - 1].trim()) s.lines.pop();
  }
  return sections;
}

/** hb deploy's steps, in the order it runs them (lib/commands/deploy.sh). */
export const DEPLOY_STAGES: { key: string; label: string; match: RegExp }[] = [
  { key: 'preflight', label: 'Preflight', match: /^Preflight$/ },
  { key: 'resolve', label: 'Resolve commit', match: /^Resolving / },
  { key: 'ci-gate', label: 'CI gate', match: /^CI gate/ },
  { key: 'checkout', label: 'Check out', match: /^Checking out / },
  { key: 'render', label: 'Render the stack', match: /^Rendering the stack/ },
  { key: 'image', label: 'Image', match: /^(Using the image CI tested|Building |Build skipped)/ },
  { key: 'start', label: 'Start the new colour', match: /^Starting .+ as (blue|green)/ },
  { key: 'health', label: 'Health', match: /^Health$/ },
  { key: 'warmup', label: 'Warm-up', match: /^Warm-up$/ },
  { key: 'cutover', label: 'Cutover', match: /^Cutover/ },
  { key: 'smoke', label: 'Smoke test', match: /^Smoke test$/ },
  { key: 'soak', label: 'Soak', match: /^Soak/ },
  { key: 'standdown', label: 'Stand down the old colour', match: /^Standing down/ },
  { key: 'prune', label: 'Prune old images', match: /^Pruning/ },
];

const REVERT = /^(Nothing to revert|Reverting to )/;
const DONE = /^(Deployed|Already live.*)$/;

export function deployStageKey(title: string): string | null {
  return DEPLOY_STAGES.find((s) => s.match.test(title))?.key ?? null;
}

const iso = (t: number | null): string | null => (t == null ? null : new Date(t).toISOString());

function errorLine(lines: string[]): string | null {
  for (let i = lines.length - 1; i >= 0; i--) {
    const m = /^error:\s*(.+)$/.exec(lines[i].trim());
    if (m) return m[1];
  }
  return null;
}

/**
 * Turns hb deploy's sections into the full stage list: every stage it can run
 * appears, so a deploy that stopped at the smoke test shows the soak and the
 * stand-down as never reached rather than leaving them out.
 */
export function buildStages(
  sections: Section[],
  finished: boolean,
  endT: number | null
): { stages: Stage[]; outcome: DeployRecord['outcome']; error: string | null } {
  const byKey = new Map<string, Section>();
  const extra: Section[] = [];
  let reverted = false;
  let deployed = false;
  let alreadyLive = false;
  let ciPending = false;
  let lastKey: string | null = null;

  for (const s of sections) {
    const key = deployStageKey(s.title);
    if (key) {
      byKey.set(key, s);
      lastKey = key;
      if (key === 'ci-gate' && s.lines.some((l) => /not finished|still pending|pending/i.test(l)) && !s.lines.some((l) => /success/.test(l))) {
        ciPending = true;
      }
    } else if (REVERT.test(s.title)) {
      reverted = true;
      extra.push(s);
    } else if (DONE.test(s.title)) {
      deployed = true;
      if (s.title.startsWith('Already live')) alreadyLive = true;
      extra.push(s);
    } else if (s.title) {
      extra.push(s);
    } else if (lastKey) {
      byKey.get(lastKey)!.lines.push(...s.lines);
    }
  }

  const error = errorLine(sections.flatMap((s) => s.lines));
  const failed = reverted || (finished && !deployed && !ciPending && (error !== null || byKey.size > 0));

  let outcome: DeployRecord['outcome'] = 'unknown';
  if (!finished) outcome = 'running';
  else if (deployed && !reverted) outcome = 'succeeded';
  else if (ciPending) outcome = 'ci-pending';
  else if (failed) outcome = 'failed';

  // Where things stopped: the last stage that ran before a revert or an error.
  const failedKey = failed ? lastKey : null;

  const ordered = sections.filter((s) => deployStageKey(s.title));
  const nextStart = (key: string): number | null => {
    const idx = ordered.findIndex((s) => deployStageKey(s.title) === key);
    const after = sections[sections.indexOf(ordered[idx]) + 1];
    return after?.startT ?? (finished ? endT : null);
  };

  const stages: Stage[] = DEPLOY_STAGES.map(({ key, label }) => {
    const s = byKey.get(key);
    let state: StageState;
    if (!s) state = outcome === 'succeeded' || alreadyLive ? 'skipped' : 'pending';
    else if (key === failedKey) state = 'failed';
    else if (!finished && key === lastKey) state = 'running';
    else state = 'done';
    return {
      key,
      label: s ? s.title : label,
      state,
      startedAt: iso(s?.startT ?? null),
      completedAt: s && s.startT != null && state !== 'running' ? iso(nextStart(key)) : null,
      lines: s?.lines ?? [],
    };
  });

  for (const s of extra) {
    stages.push({
      key: REVERT.test(s.title) ? 'revert' : DONE.test(s.title) ? 'done' : `step:${s.title}`,
      label: s.title,
      state: REVERT.test(s.title) ? 'failed' : 'done',
      startedAt: iso(s.startT),
      completedAt: null,
      lines: s.lines,
    });
  }

  return { stages, outcome, error: outcome === 'failed' ? error : null };
}

// --- The watcher's log (watch.log) ---------------------------------------------

const WATCH_LINE = /^\[(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\] ?(.*)$/;

/**
 * hb watch writes every line with its time (lib/commands/watch.sh), including
 * the full hb deploy output of each deploy it runs, between "deploying <tag>"
 * and its verdict. Deploys run by hand from a terminal are not in it; deploys
 * started from the dashboard or an agent are kept as actions instead.
 */
export function parseWatchLog(text: string): DeployRecord[] {
  const records: DeployRecord[] = [];
  let current: { tag: string; start: number; lines: LogLine[] } | null = null;

  const close = (end: number | null, verdict: 'succeeded' | 'failed' | 'ci-pending' | null) => {
    if (!current) return;
    const sections = splitSections(current.lines);
    const finished = verdict !== null;
    const built = buildStages(sections, finished, end);
    records.push({
      source: 'watch.log',
      actionId: null,
      tag: current.tag,
      startedAt: new Date(current.start).toISOString(),
      completedAt: end == null ? null : new Date(end).toISOString(),
      outcome: verdict ?? built.outcome,
      error: built.error,
      stages: built.stages,
    });
    current = null;
  };

  for (const line of text.split('\n')) {
    const m = WATCH_LINE.exec(line);
    if (!m) {
      if (current && line.trim()) current.lines.push({ t: null, text: line });
      continue;
    }
    const t = Date.parse(m[1]);
    const msg = m[2];
    const start = /^deploying ([0-9a-f]{7,40})$/.exec(msg);
    if (start) {
      close(null, null);
      current = { tag: start[1].slice(0, 12), start: t, lines: [] };
      continue;
    }
    if (!current) continue;
    if (/^deploy of [0-9a-f]+ finished/.test(msg)) close(t, 'succeeded');
    else if (/^deploy of [0-9a-f]+ failed/.test(msg)) close(t, 'failed');
    else if (/^CI not finished for /.test(msg)) close(t, 'ci-pending');
    else current.lines.push({ t, text: msg });
  }
  if (current) close(null, null);
  return records;
}
