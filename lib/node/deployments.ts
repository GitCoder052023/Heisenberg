import fs from 'node:fs';
import path from 'node:path';
import type { ActionRecord, CheckState, CiJob, DeployRecord, DeploymentDetail, DeploymentSummary, Failure, JobLog, RunRef } from './types.ts';
import type { ActionStore } from './actions.ts';
import { liveJobLog, runnerLocations } from './diag.ts';
import { buildStages, parseWatchLog, splitSections } from './deploylog.ts';
import { run, SHA } from './exec.ts';
import { extractFailures, prepareLogLines } from './failures.ts';
import type { GhJob, GhRun, GitHub } from './github.ts';
import type { Settings } from './hb.ts';
import { failedReleases, listIncidents, readState, type ProductionReader } from './state.ts';

/** How many commits of the branch the list shows. */
const LIST_SIZE = 25;

const runRef = (r: GhRun): RunRef => ({
  id: r.id,
  attempt: r.run_attempt,
  workflow: r.name,
  event: r.event,
  branch: r.head_branch,
  status: r.status,
  conclusion: r.conclusion,
  createdAt: r.created_at,
  url: r.html_url,
  title: r.display_title,
});

interface Commit {
  sha: string;
  message: string;
  author: string;
  date: string | null;
}

/**
 * Every commit on the deploy branch, from the push to live: its CI check (the
 * same question hb deploy's CI gate asks), the deploys that tried it, and what
 * the state directory says happened to it.
 */
export class Deployments {
  private gh: GitHub;
  private prod: ProductionReader;
  private actions: ActionStore;
  private s: Settings;
  private checks_ = new Map<string, { at: number; value: CheckState | null }>();
  private listCache: { at: number; value: Promise<DeploymentSummary[]> } | null = null;
  private watch: { key: string; records: DeployRecord[] } | null = null;

  constructor(gh: GitHub, prod: ProductionReader, actions: ActionStore, settings: Settings) {
    this.gh = gh;
    this.prod = prod;
    this.actions = actions;
    this.s = settings;
  }

  // --- CI ----------------------------------------------------------------------

  /**
   * The newest run of the check named ci.check for each commit, across every
   * workflow run that tested it: what lib/github.sh asks before a deploy. One
   * GraphQL call for the lot; settled answers are kept for an hour.
   */
  async checks(shas: string[]): Promise<Map<string, CheckState | null>> {
    const out = new Map<string, CheckState | null>();
    if (!this.gh.enabled || !this.s.ciCheck) return out;
    const wanted: string[] = [];
    for (const sha of shas) {
      const hit = this.checks_.get(sha);
      const settled = hit?.value?.status === 'completed';
      if (hit && Date.now() - hit.at < (settled ? 3_600_000 : 8_000)) out.set(sha, hit.value);
      else wanted.push(sha);
    }
    if (!wanted.length) return out;

    const fields = wanted
      .map(
        (_sha, i) =>
          `c${i}: object(oid: $s${i}) { ... on Commit { checkSuites(first: 50) { nodes { checkRuns(first: 10, filterBy: {checkName: $check, checkType: ALL}) { nodes { status conclusion startedAt completedAt url } } } } } }`
      )
      .join('\n');
    const decl = wanted.map((_s, i) => `$s${i}: GitObjectID!`).join(', ');
    const vars: Record<string, unknown> = { owner: this.gh.owner, name: this.gh.name, check: this.s.ciCheck };
    wanted.forEach((sha, i) => (vars[`s${i}`] = sha));
    type Node = { status: string; conclusion: string | null; startedAt: string | null; completedAt: string | null; url: string };
    const data = await this.gh.graphql<{ repository: Record<string, { checkSuites: { nodes: { checkRuns: { nodes: Node[] } }[] } } | null> }>(
      `query($owner: String!, $name: String!, $check: String!, ${decl}) { repository(owner: $owner, name: $name) { ${fields} } }`,
      vars,
      5_000
    );
    wanted.forEach((sha, i) => {
      const runs = (data.repository[`c${i}`]?.checkSuites.nodes ?? []).flatMap((n) => n.checkRuns.nodes);
      const latest = runs.sort((a, b) => (a.startedAt ?? '').localeCompare(b.startedAt ?? '')).pop();
      const value: CheckState | null = latest
        ? {
            status: latest.status.toLowerCase() as CheckState['status'],
            conclusion: latest.conclusion?.toLowerCase() ?? null,
            url: latest.url,
            startedAt: latest.startedAt,
            completedAt: latest.completedAt,
          }
        : null;
      this.checks_.set(sha, { at: Date.now(), value });
      out.set(sha, value);
    });
    return out;
  }

  // --- Deploy records ------------------------------------------------------------

  private watchRecords(): DeployRecord[] {
    const file = path.join(this.s.logDir, 'watch.log');
    let stat: fs.Stats;
    try {
      stat = fs.statSync(file);
    } catch {
      return [];
    }
    const key = `${stat.size}:${stat.mtimeMs}`;
    if (this.watch?.key !== key) this.watch = { key, records: parseWatchLog(fs.readFileSync(file, 'utf8')) };
    // A deploy the log never closed, with no deploy holding the lock now: the
    // watcher was stopped part-way. Its outcome is unknown, not "running".
    const locked = fs.existsSync(path.join(this.s.state, 'deploy.lock'));
    return this.watch.records.map((r) => (r.outcome === 'running' && !locked ? { ...r, outcome: 'unknown' as const } : r));
  }

  /** A deploy started from the dashboard or an agent, read back into stages. */
  actionRecord(action: ActionRecord): DeployRecord | null {
    if (action.type !== 'deploy') return null;
    const { lines } = this.actions.lines(action.id);
    const finished = action.status !== 'running';
    const built = buildStages(splitSections(lines), finished, action.endedAt ? Date.parse(action.endedAt) : null);
    return {
      source: 'action',
      actionId: action.id,
      tag: (action.sha ?? '').slice(0, 12),
      startedAt: action.startedAt,
      completedAt: action.endedAt,
      outcome: built.outcome,
      error: built.error,
      stages: built.stages,
    };
  }

  deployRecordsFor(sha: string): DeployRecord[] {
    const tag = sha.slice(0, 12);
    const fromLog = this.watchRecords().filter((r) => tag.startsWith(r.tag) || r.tag.startsWith(tag));
    const fromActions = this.actions
      .list(200)
      .filter((a) => a.type === 'deploy' && a.sha && (sha.startsWith(a.sha) || a.sha.startsWith(sha.slice(0, a.sha.length))))
      .map((a) => this.actionRecord(a))
      .filter((r): r is DeployRecord => r !== null);
    return [...fromLog, ...fromActions].sort((a, b) => (b.startedAt ?? '').localeCompare(a.startedAt ?? ''));
  }

  // --- Status ----------------------------------------------------------------------

  private derive(
    sha: string,
    check: CheckState | null,
    run: GhRun | null,
    deploys: DeployRecord[],
    ctx: { failed: Map<string, { gate: string; at: string }>; currentTag: string; everLive: Set<string> }
  ): Pick<DeploymentSummary, 'status' | 'statusDetail' | 'failedGate' | 'notes'> {
    const tag = sha.slice(0, 12);
    const notes: string[] = [];
    const failure = ctx.failed.get(tag);
    const latest = deploys[0];

    if (latest?.outcome === 'running' && latest.stages.some((st) => st.state !== 'pending')) {
      const stage = latest.stages.find((st) => st.state === 'running');
      return { status: 'deploying', statusDetail: stage ? `hb deploy: ${stage.label}` : 'hb deploy running', failedGate: null, notes };
    }
    if (tag === ctx.currentTag) {
      if (failure) notes.push(`it is still marked failed at "${failure.gate}" from an earlier attempt; the watcher will not redeploy it on its own.`);
      return { status: 'live', statusDetail: 'serving production', failedGate: null, notes };
    }
    if (failure?.gate === 'rolled-back') return { status: 'rolled_back', statusDetail: 'rolled back by hb rollback', failedGate: 'rolled-back', notes };
    if (failure && failure.gate !== 'ci') {
      return { status: 'failed', statusDetail: `failed its ${failure.gate} gate; production was reverted or never touched`, failedGate: failure.gate, notes };
    }
    if (ctx.everLive.has(tag) || deploys.some((d) => d.outcome === 'succeeded')) {
      return { status: 'superseded', statusDetail: 'served production before; a newer release replaced it', failedGate: null, notes };
    }
    if (failure?.gate === 'ci') return { status: 'ci_failed', statusDetail: `${this.s.ciCheck || 'CI'} failed; never deployed`, failedGate: 'ci', notes };

    if (check) {
      if (check.status !== 'completed') return { status: check.status === 'in_progress' ? 'ci_running' : 'queued', statusDetail: `${this.s.ciCheck} ${check.status.replace('_', ' ')}`, failedGate: null, notes };
      if (check.conclusion === 'success') return { status: 'ci_passed', statusDetail: `${this.s.ciCheck} passed; not deployed`, failedGate: null, notes };
      if (check.conclusion === 'cancelled') return { status: 'cancelled', statusDetail: `${this.s.ciCheck} was cancelled (hb deploy reads this as still pending)`, failedGate: null, notes };
      return { status: 'ci_failed', statusDetail: `${this.s.ciCheck}: ${check.conclusion}`, failedGate: 'ci', notes };
    }
    if (run && run.status !== 'completed') return { status: run.status === 'in_progress' ? 'ci_running' : 'queued', statusDetail: `${run.name} ${run.status.replace('_', ' ')}`, failedGate: null, notes };
    if (this.s.ciRequired && this.s.ciCheck && this.gh.enabled) notes.push(`no "${this.s.ciCheck}" check has reported on this commit.`);
    if (run?.conclusion && run.conclusion !== 'success') return { status: 'ci_failed', statusDetail: `${run.name}: ${run.conclusion}`, failedGate: null, notes };
    return { status: 'not_deployed', statusDetail: 'not deployed', failedGate: null, notes };
  }

  private summarize(commit: Commit, run: GhRun | null, check: CheckState | null, ctx: Parameters<Deployments['derive']>[4]): DeploymentSummary {
    const deploys = this.deployRecordsFor(commit.sha);
    const d = this.derive(commit.sha, check, run, deploys, ctx);
    const deploy = deploys[0];
    return {
      sha: commit.sha,
      tag: commit.sha.slice(0, 12),
      message: commit.message.split('\n')[0],
      author: commit.author,
      committedAt: commit.date,
      ...d,
      isLive: commit.sha.slice(0, 12) === ctx.currentTag,
      runId: run?.id ?? null,
      runAttempt: run?.run_attempt ?? null,
      runUrl: run?.html_url ?? null,
      check,
      ciStartedAt: check?.startedAt ?? run?.run_started_at ?? null,
      ciCompletedAt: check?.completedAt ?? (run?.status === 'completed' ? run.updated_at : null),
      deployStartedAt: deploy?.startedAt ?? null,
      deployCompletedAt: deploy?.completedAt ?? null,
    };
  }

  private context() {
    return { failed: failedReleases(this.s.state), currentTag: readState(this.s.state, 'current-tag'), everLive: this.prod.everLive() };
  }

  /** The branch's newest commits: GitHub's view when there is one, else the production checkout's. */
  private async commits(): Promise<Commit[]> {
    if (this.gh.enabled) {
      try {
        const list = await this.gh.api<{ sha: string; commit: { message: string; author: { name: string; date: string } } }[]>(
          this.gh.r(`commits?sha=${encodeURIComponent(this.s.branch)}&per_page=${LIST_SIZE}`),
          8_000
        );
        return list.map((c) => ({ sha: c.sha, message: c.commit.message, author: c.commit.author.name, date: c.commit.author.date }));
      } catch {
        /* fall back to git */
      }
    }
    const res = await run('git', ['-C', this.s.repo, 'log', `-${LIST_SIZE}`, '--format=%H%x1f%an%x1f%cI%x1f%s', `origin/${this.s.branch}`], { timeoutMs: 10_000 });
    if (!res.ok) return [];
    return res.stdout
      .split('\n')
      .filter(Boolean)
      .map((l) => {
        const [sha, author, date, message] = l.split('\x1f');
        return { sha, author, date, message };
      });
  }

  /** The latest workflow run for each commit on the branch. */
  private async runsBySha(): Promise<Map<string, GhRun>> {
    const out = new Map<string, GhRun>();
    if (!this.gh.enabled) return out;
    const data = await this.gh
      .api<{ workflow_runs: GhRun[] }>(this.gh.r(`actions/runs?branch=${encodeURIComponent(this.s.branch)}&per_page=100`), 8_000)
      .catch(() => ({ workflow_runs: [] as GhRun[] }));
    for (const r of data.workflow_runs) if (!out.has(r.head_sha)) out.set(r.head_sha, r);
    return out;
  }

  /** Served from the last answer while a fresh one loads, so the list never waits on GitHub after the first time. */
  list(): Promise<DeploymentSummary[]> {
    const now = Date.now();
    if (!this.listCache || now - this.listCache.at > 60_000) {
      this.listCache = { at: now, value: this.load() };
      return this.listCache.value;
    }
    if (now - this.listCache.at > 5_000) {
      const fresh = this.load();
      fresh.then(
        () => (this.listCache = { at: Date.now(), value: fresh }),
        () => {}
      );
    }
    return this.listCache.value;
  }

  invalidate(): void {
    this.listCache = null;
    this.gh.invalidate();
  }

  private async load(): Promise<DeploymentSummary[]> {
    const [commits, runs] = await Promise.all([this.commits(), this.runsBySha()]);
    const ctx = this.context();
    // A commit live without being on the branch's recent history (an older one rolled back to, say).
    const currentSha = readState(this.s.state, 'current-sha');
    if (/^[0-9a-f]{40}$/.test(currentSha) && !commits.some((c) => c.sha === currentSha)) {
      commits.unshift({ sha: currentSha, message: await this.prod.commitMessage(currentSha), author: '', date: null });
    }
    const checks = await this.checks(commits.map((c) => c.sha)).catch(() => new Map<string, CheckState | null>());
    return commits.map((c) => this.summarize(c, runs.get(c.sha) ?? null, checks.get(c.sha) ?? null, ctx));
  }

  async detail(shaIn: string, runId?: number, attempt?: number): Promise<DeploymentDetail> {
    const sha = await this.resolveSha(shaIn);
    const runs = this.gh.enabled
      ? (await this.gh.api<{ workflow_runs: GhRun[] }>(this.gh.r(`actions/runs?head_sha=${sha}&per_page=30`), 8_000).catch(() => ({ workflow_runs: [] as GhRun[] })))
          .workflow_runs
      : [];
    // The run on the deploy branch is the release's; others for the same commit (a pull request) are listed too.
    const onBranch = runs.filter((r) => r.head_branch === this.s.branch);
    const primary = runs.find((r) => r.id === runId) ?? onBranch.find((r) => r.conclusion !== 'cancelled') ?? onBranch[0] ?? runs[0] ?? null;
    const check = (await this.checks([sha]).catch(() => new Map())).get(sha) ?? null;
    const commit = await this.commit(sha);
    const summary = this.summarize(commit, primary, check, this.context());

    let jobs: CiJob[] = [];
    let ref: RunRef | null = null;
    if (primary) {
      const att = attempt && attempt >= 1 && attempt <= primary.run_attempt ? attempt : primary.run_attempt;
      ref = { ...runRef(primary), attempt: att };
      jobs = await this.jobs(primary, att);
    }
    const images = await this.prod.images();
    return {
      summary,
      runs: runs.map(runRef),
      run: ref,
      jobs,
      deploys: this.deployRecordsFor(sha),
      incidents: listIncidents(this.s.state).filter((i) => i.tag && (sha.startsWith(i.tag) || i.tag.startsWith(sha.slice(0, 12)))),
      imageAvailable: images.some((i) => i.tag === sha.slice(0, 12)),
    };
  }

  private async commit(sha: string): Promise<Commit> {
    if (this.gh.enabled) {
      try {
        const c = await this.gh.api<{ sha: string; commit: { message: string; author: { name: string; date: string } } }>(this.gh.r(`commits/${sha}`), 3_600_000);
        return { sha: c.sha, message: c.commit.message, author: c.commit.author.name, date: c.commit.author.date };
      } catch {
        /* fall back to git */
      }
    }
    const res = await run('git', ['-C', this.s.repo, 'log', '-1', '--format=%H%x1f%an%x1f%cI%x1f%s', sha], { timeoutMs: 5_000 });
    const [full, author, date, message] = res.ok ? res.stdout.trim().split('\x1f') : [sha, '', '', ''];
    return { sha: full || sha, author, date: date || null, message };
  }

  private async resolveSha(sha: string): Promise<string> {
    if (!SHA.test(sha)) throw new Error('not a commit SHA');
    if (sha.length === 40) return sha;
    const local = await run('git', ['-C', this.s.repo, 'rev-parse', '--verify', '--quiet', `${sha}^{commit}`], { timeoutMs: 5_000 });
    if (local.ok && local.stdout.trim()) return local.stdout.trim();
    if (!this.gh.enabled) throw new Error(`no commit ${sha} in the production checkout`);
    return (await this.gh.api<{ sha: string }>(this.gh.r(`commits/${sha}`), 3_600_000)).sha;
  }

  private async jobs(r: GhRun, attempt: number): Promise<CiJob[]> {
    const done = r.status === 'completed' || attempt < r.run_attempt;
    const data = await this.gh.api<{ jobs: GhJob[] }>(this.gh.r(`actions/runs/${r.id}/attempts/${attempt}/jobs?per_page=100`), done ? 600_000 : 4_000);
    const jobs = [...data.jobs].sort((a, b) => (a.started_at ?? '9').localeCompare(b.started_at ?? '9'));
    return Promise.all(
      jobs.map(async (j): Promise<CiJob> => {
        let failures: Failure[] = [];
        if (j.conclusion === 'failure') failures = (await this.jobLog(j.id).catch(() => null))?.failures ?? [];
        return {
          id: j.id,
          name: j.name,
          status: j.status,
          conclusion: j.conclusion,
          startedAt: j.started_at,
          completedAt: j.completed_at,
          runnerName: j.runner_name,
          url: j.html_url,
          steps: (j.steps ?? []).map((st) => ({
            number: st.number,
            name: st.name,
            status: st.status,
            conclusion: st.conclusion,
            startedAt: st.started_at,
            completedAt: st.completed_at,
          })),
          failures,
        };
      })
    );
  }

  /**
   * A job's log: GitHub's copy once it has one, otherwise the runner's live copy
   * from _diag (hb's own runners only), the only one there is while a run goes.
   */
  async jobLog(jobId: number): Promise<JobLog> {
    const job = await this.gh.api<GhJob>(this.gh.r(`actions/jobs/${jobId}`), 4_000);
    const live = job.status !== 'completed';
    let text: string | null = null;
    let source: JobLog['source'] = 'none';
    if (!live) {
      const p = this.gh.r(`actions/jobs/${jobId}/logs`);
      text = await this.gh.text(p, 15_000);
      if (text) {
        this.gh.pin(p, 86_400_000, 'text');
        source = 'github';
      }
    }
    if (!text) {
      const loc = runnerLocations(this.s).find((r) => r.githubName === job.runner_name);
      if (loc) {
        text = await liveJobLog(this.s, loc, job.name);
        if (text) source = 'runner';
      }
    }
    if (!text) return { lines: [], failures: [], source, live, truncated: false };
    let lines = prepareLogLines(text.replace(/^﻿/, ''));
    const failures = extractFailures(lines);
    const MAX = 25_000;
    const truncated = lines.length > MAX;
    if (truncated) {
      const offset = lines.length - MAX;
      lines = lines.slice(offset);
      for (const f of failures) f.line -= offset;
    }
    return { lines, failures, source, live, truncated };
  }
}
