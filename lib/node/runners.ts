import fs from 'node:fs';
import path from 'node:path';
import type { QueuedRun, RunnerInfo, RunnersState } from './types.ts';
import { runnerLocations, workerSummary } from './diag.ts';
import { run } from './exec.ts';
import type { GhRun, GhRunner, GitHub } from './github.ts';
import type { Settings } from './hb.ts';
import { readState } from './state.ts';

/** A queued run older than this is called stale. */
const STALE_MINUTES = 30;

/**
 * hb's runners (hb runners) and the runs waiting for them. hb watch starts the
 * runners while GitHub has work queued and stops them once idle, so "no runner
 * online" is normal between runs; it is worth an alert only while runs wait.
 */
export async function runnersState(gh: GitHub, s: Settings): Promise<RunnersState> {
  const locations = runnerLocations(s);
  if (!s.runners.enabled) {
    return { enabled: false, runners: [], queue: [], idleSince: null, guards: [], alerts: [] };
  }
  const [ghRunners, active, df, locals, summaries] = await Promise.all([
    gh.api<{ runners: GhRunner[] }>(gh.r('actions/runners?per_page=100'), 5_000).catch(() => ({ runners: [] as GhRunner[] })),
    activeRuns(gh),
    run('df', ['-Pg', s.state || '/'], { timeoutMs: 5_000 }),
    Promise.all(
      locations.map(async (r) => {
        if (r.container) {
          const res = await run(s.docker, ['inspect', '-f', '{{.State.Status}} since {{.State.StartedAt}}', r.container], { timeoutMs: 5_000 });
          return res.ok ? `container ${res.stdout.trim()}` : 'not running';
        }
        // The native runner is a macOS launchd service; there is none on Linux.
        if (process.platform !== 'darwin') return 'not available on this platform';
        const res = await run('/bin/sh', ['-c', 'launchctl list | grep -F "$1" | head -1', 'sh', `actions.runner`], { timeoutMs: 5_000 });
        const line = res.stdout.trim();
        if (!line) return 'launchd service not loaded';
        return /^\d+/.test(line) ? `launchd service running (pid ${line.split(/\s+/)[0]})` : 'launchd service loaded, not running';
      })
    ),
    Promise.all(locations.map((r) => workerSummary(s, r).catch(() => null))),
  ]);

  const runners: RunnerInfo[] = locations.map((r, i) => {
    const g = ghRunners.runners.find((x) => x.name === r.githubName);
    const d = summaries[i];
    return {
      kind: r.kind,
      name: r.githubName,
      githubStatus: g ? g.status : 'absent',
      busy: g?.busy ?? false,
      localState: locals[i],
      currentJob: d?.jobName ? { name: d.jobName, startedAt: d.startedAt, finished: d.finished, result: d.result } : null,
    };
  });

  const now = Date.now();
  const queue: QueuedRun[] = [...active]
    .sort((a, b) => a.created_at.localeCompare(b.created_at))
    .map((r) => {
      const age = Math.round((now - Date.parse(r.created_at)) / 60_000);
      const stale = r.status !== 'in_progress' && age >= STALE_MINUTES;
      return {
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
        headSha: r.head_sha,
        ageMinutes: age,
        stale,
        reason: r.status === 'in_progress' ? 'running' : stale ? `queued for ${age}m` : 'waiting for a runner',
      };
    });

  // The host guard's own conditions (ci-runner/hooks/job-started.sh).
  const freeGb = Number(df.stdout.trim().split('\n')[1]?.split(/\s+/)[3] ?? NaN);
  const lock = fs.existsSync(path.join(s.state, 'deploy.lock'));
  const guards = [
    {
      label: `Free disk at least ${s.runners.minFreeGb} GiB`,
      ok: freeGb >= s.runners.minFreeGb,
      detail: Number.isFinite(freeGb) ? `${freeGb} GiB free` : 'could not read df',
    },
    { label: 'No production deploy in flight', ok: !lock, detail: lock ? 'deploy.lock is held: jobs wait for it' : 'deploy.lock absent' },
  ];

  const alerts: string[] = [];
  const waiting = queue.filter((q) => q.status !== 'in_progress');
  if (waiting.length && runners.every((r) => r.githubStatus !== 'online')) {
    alerts.push(`${waiting.length} run(s) waiting and no runner online. hb watch starts them on its next poll; or start them now.`);
  }
  for (const q of queue) if (q.stale) alerts.push(`Run ${q.id} (${q.workflow}, ${q.headSha.slice(0, 7)}) has been queued for ${q.ageMinutes}m.`);
  for (const r of runners) {
    if (r.currentJob && !r.currentJob.finished && !r.busy && r.githubStatus === 'online') {
      alerts.push(`${r.name} is still running "${r.currentJob.name}" but GitHub does not list it as busy: GitHub may have dropped the job.`);
    }
  }

  const idle = readState(s.state, 'runners-idle-since');
  return {
    enabled: true,
    runners,
    queue,
    idleSince: /^\d+$/.test(idle) ? new Date(Number(idle) * 1000).toISOString() : null,
    guards,
    alerts,
  };
}

async function activeRuns(gh: GitHub): Promise<GhRun[]> {
  if (!gh.enabled) return [];
  const statuses = ['queued', 'in_progress', 'waiting', 'requested', 'pending'];
  const lists = await Promise.all(
    statuses.map((st) => gh.api<{ workflow_runs: GhRun[] }>(gh.r(`actions/runs?status=${st}&per_page=30`), 5_000).catch(() => ({ workflow_runs: [] as GhRun[] })))
  );
  const seen = new Map<number, GhRun>();
  for (const l of lists) for (const r of l.workflow_runs) seen.set(r.id, r);
  return [...seen.values()];
}
