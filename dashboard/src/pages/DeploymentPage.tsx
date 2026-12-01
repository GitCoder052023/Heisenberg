import { ArrowLeft, ChevronDown, ChevronRight, ExternalLink, FileWarning, RefreshCcw, RotateCcw, Server, Square, Upload } from 'lucide-react';
import { useEffect, useState, type ReactNode } from 'react';
import { Link, useParams, useSearchParams } from 'react-router-dom';
import { useActions } from '../components/Actions.tsx';
import { DeploySheet, RollbackSheet } from '../components/Dialogs.tsx';
import { FailureList, JobLog } from '../components/JobLog.tsx';
import { useOverview } from '../components/Layout.tsx';
import { Section } from '../components/Page.tsx';
import { DeployStatus, ghState, StateIcon, type IconState } from '../components/Status.tsx';
import { Button } from '../components/ui.tsx';
import { usePoll } from '../lib/api.ts';
import { Ansi } from '../lib/ansi.tsx';
import { ago, clock, commitUrl, duration, gateName, imageRef, short } from '../lib/format.ts';
import type { CiJob, DeploymentDetail, DeploymentStatus, DeployRecord, Overview, Stage } from '../lib/types.ts';

const ACTIVE = new Set<DeploymentStatus>(['queued', 'ci_running', 'deploying']);
const DEPLOYABLE = new Set<DeploymentStatus>(['ci_passed', 'superseded', 'failed', 'rolled_back', 'not_deployed']);

function StageRow({ stage, defaultOpen }: { stage: Stage; defaultOpen: boolean }) {
  const [open, setOpen] = useState(defaultOpen);
  useEffect(() => {
    if (defaultOpen) setOpen(true);
  }, [defaultOpen]);
  const has = stage.lines.length > 0;
  const time =
    stage.startedAt && stage.completedAt ? duration(stage.startedAt, stage.completedAt) : stage.state === 'running' && stage.startedAt ? duration(stage.startedAt, null) : '';
  return (
    <li>
      <button
        type="button"
        disabled={!has}
        aria-expanded={has ? open : undefined}
        onClick={() => setOpen(!open)}
        className={`flex w-full items-center gap-3 px-5 py-2.5 text-left text-sm ${has ? 'hover:bg-gray-50' : 'cursor-default'} ${stage.state === 'failed' ? 'bg-red-50/60' : ''}`}
      >
        <StateIcon state={stage.state} />
        <span className={`min-w-0 flex-1 truncate ${stage.state === 'pending' || stage.state === 'skipped' ? 'text-gray-400' : ''}`}>{stage.label}</span>
        <span className="tabular text-xs text-gray-500">{time}</span>
        <span className="w-4">{has && (open ? <ChevronDown className="size-4 text-gray-400" /> : <ChevronRight className="size-4 text-gray-400" />)}</span>
      </button>
      {open && has && (
        <div className="log mx-5 mb-3 max-h-[480px] overflow-auto whitespace-pre-wrap break-all rounded-lg bg-[#0b0d10] px-4 py-3 text-[#d6dae0]">
          {stage.lines.map((l, i) => (
            <div key={i} className={/^\s*(error|fatal)\b|✘|FAIL/i.test(l) ? 'bg-red-500/15' : ''}>
              <Ansi text={l} />
            </div>
          ))}
        </div>
      )}
    </li>
  );
}

function StageList({ stages }: { stages: Stage[] }) {
  return (
    <ul className="divide-y divide-gray-100">
      {stages.map((s) => (
        <StageRow key={s.key} stage={s} defaultOpen={s.state === 'failed' || s.state === 'running'} />
      ))}
    </ul>
  );
}

function JobRow({ job, defaultOpen }: { job: CiJob; defaultOpen: boolean }) {
  const [open, setOpen] = useState(defaultOpen);
  const [showLog, setShowLog] = useState(defaultOpen);
  useEffect(() => {
    if (defaultOpen) {
      setOpen(true);
      setShowLog(true);
    }
  }, [defaultOpen]);
  const state = ghState(job.status, job.conclusion);
  const live = job.status !== 'completed';
  return (
    <li>
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
        className={`flex w-full items-center gap-3 px-5 py-3 text-left hover:bg-gray-50 ${state === 'failed' ? 'bg-red-50/60' : ''}`}
      >
        <StateIcon state={state} />
        <span className="min-w-0 flex-1">
          <span className="block truncate text-sm font-medium">{job.name}</span>
          <span className="block text-xs text-gray-500">
            {job.runnerName ? `on ${job.runnerName}` : job.status === 'queued' ? 'waiting for a runner' : '—'}
            {job.failures.length > 0 && (
              <span className="text-red-700">
                {' '}
                · {job.failures.length} failure{job.failures.length === 1 ? '' : 's'}
              </span>
            )}
          </span>
        </span>
        <span className="tabular text-xs text-gray-500">{job.startedAt ? duration(job.startedAt, job.completedAt) : ''}</span>
        {open ? <ChevronDown className="size-4 text-gray-400" /> : <ChevronRight className="size-4 text-gray-400" />}
      </button>
      {open && (
        <div className="space-y-3 px-5 pb-4">
          {job.steps.length > 0 && (
            <ol className="grid gap-0.5 rounded-lg border border-gray-100 py-1 text-sm">
              {job.steps.map((s) => (
                <li key={s.number} className="flex items-center gap-2.5 px-3 py-1">
                  <StateIcon state={ghState(s.status, s.conclusion)} className="size-3.5" />
                  <span className={`min-w-0 flex-1 truncate ${s.conclusion === 'skipped' ? 'text-gray-400' : ''}`}>{s.name}</span>
                  <span className="tabular text-xs text-gray-400">
                    {s.startedAt && s.status === 'completed' ? duration(s.startedAt, s.completedAt) : s.status === 'in_progress' ? 'running' : ''}
                  </span>
                </li>
              ))}
            </ol>
          )}
          <div className="flex items-center gap-3 text-xs">
            <button type="button" className="font-medium text-gray-700 hover:underline" onClick={() => setShowLog(!showLog)}>
              {showLog ? 'Hide log' : live ? 'Show live log' : 'Show log'}
            </button>
            {job.url && (
              <a className="inline-flex items-center gap-1 text-gray-500 hover:underline" href={job.url} target="_blank" rel="noreferrer">
                GitHub <ExternalLink className="size-3" />
              </a>
            )}
          </div>
          {showLog && <JobLog jobId={job.id} live={live} />}
        </div>
      )}
    </li>
  );
}

type Phase = { label: string; state: IconState; detail: string };

/** The release at a glance: where it got to and how long each part took. */
function Pipeline({ data, deploy, github, ciCheck }: { data: DeploymentDetail; deploy: DeployRecord | undefined; github: boolean; ciCheck: string }) {
  const s = data.summary;
  const run = data.run;
  const check = s.check;
  const ciState: IconState = !github ? 'skipped' : run ? ghState(run.status, run.conclusion) : 'pending';
  const checkState: IconState = check ? ghState(check.status, check.conclusion) : run && run.status !== 'completed' ? 'pending' : 'skipped';
  const deployState: IconState =
    deploy?.outcome === 'running'
      ? 'running'
      : deploy?.outcome === 'failed'
        ? 'failed'
        : deploy?.outcome === 'succeeded' || s.status === 'live' || s.status === 'superseded' || s.status === 'rolled_back'
          ? 'done'
          : s.status === 'failed'
            ? 'failed'
            : 'pending';
  const liveState: IconState = s.status === 'live' ? 'running' : s.status === 'superseded' ? 'done' : s.status === 'rolled_back' || s.status === 'failed' ? 'failed' : 'pending';
  const phases: Phase[] = [
    { label: 'Commit', state: 'done', detail: s.committedAt ? ago(s.committedAt) : short(s.sha) },
    {
      label: 'CI',
      state: ciState,
      detail: !github ? 'no GitHub repository' : s.ciStartedAt ? duration(s.ciStartedAt, s.ciCompletedAt) : run ? run.status.replace('_', ' ') : 'not started',
    },
    // Without ci.check there is nothing gating deploys on CI, so no gate phase.
    ...(ciCheck ? [{ label: gateName(ciCheck), state: checkState, detail: check ? (check.conclusion ?? check.status.replace('_', ' ')) : 'not reported yet' }] : []),
    {
      label: 'Deploy',
      state: deployState,
      detail: deploy?.startedAt
        ? duration(deploy.startedAt, deploy.completedAt)
        : deploy?.outcome === 'ci-pending'
          ? 'waiting for CI'
          : deployState === 'done'
            ? 'not recorded'
            : deployState === 'failed'
              ? (s.failedGate ?? 'failed')
              : '—',
    },
    {
      label: 'Production',
      state: liveState,
      detail: s.status === 'live' ? 'serving now' : s.status === 'superseded' ? 'replaced' : s.status === 'rolled_back' ? 'rolled back' : s.status === 'failed' ? 'reverted' : '—',
    },
  ];
  return (
    <ol className={`mb-8 grid grid-cols-2 gap-px overflow-hidden rounded-xl border border-gray-200 bg-gray-200 ${phases.length === 5 ? 'sm:grid-cols-5' : 'sm:grid-cols-4'}`}>
      {phases.map((p, i) => (
        <li key={p.label} className="relative bg-white px-4 py-3.5">
          <div className="flex min-w-0 items-center gap-2 text-xs font-medium tracking-wide text-gray-500">
            <span className="tabular text-gray-300">{i + 1}</span>
            <span className={`truncate ${p.label.startsWith('"') ? 'normal-case' : 'uppercase'}`}>{p.label}</span>
          </div>
          <div className="mt-1.5 flex items-center gap-2 text-sm font-medium">
            {p.label === 'Production' && p.state === 'running' ? <span className="pulse size-2.5 shrink-0 rounded-full bg-emerald-500" /> : <StateIcon state={p.state} />}
            <span className="tabular truncate">{p.detail}</span>
          </div>
        </li>
      ))}
    </ol>
  );
}

function deployNote(d: DeploymentDetail, branch: string, gate: string): string {
  const s = d.summary;
  if (s.status === 'live' || s.status === 'superseded') {
    return 'This release went live, but its deploy output was not recorded: it was deployed with hb deploy from a terminal. Deploys started here or by an agent, and the ones the watcher runs, keep their full output.';
  }
  if (s.status === 'ci_failed' || s.status === 'cancelled') return `Not deployed: its ${gate} did not pass, so hb deploy would refuse it.`;
  if (s.status === 'ci_passed') {
    return `Not deployed yet. The watcher deploys the newest commit on ${branch || 'the deploy branch'} by itself once its ${gate} passes, unless auto-deploy is paused.`;
  }
  if (s.status === 'queued' || s.status === 'ci_running') return 'Waiting for CI.';
  return 'Nothing deployed yet.';
}

function checkNote(check: DeploymentDetail['summary']['check'], o: Overview | null): string {
  const gate = gateName(o?.ciCheck);
  if (check) return `${gate}: ${check.conclusion ?? check.status.replace('_', ' ')}`;
  if (!o?.ciCheck) return 'No CI check is configured for deploys (ci.check), so hb deploy does not wait for CI.';
  if (o.ciRequired) return `The ${gate} has not reported on this commit yet; hb deploy waits for it and refuses a failure.`;
  return `The ${gate} has not reported on this commit yet. CI is not required for deploys here.`;
}

function deploySource(d: DeployRecord): ReactNode {
  if (d.source === 'action') {
    return d.actionId ? (
      <>
        Started from hb dash or an agent ·{' '}
        <Link to={`/activity/${d.actionId}`} className="underline-offset-2 hover:underline">
          full output
        </Link>
      </>
    ) : (
      'Started from hb dash or an agent'
    );
  }
  return 'Run by the auto-deploy watcher (watch.log)';
}

export function DeploymentPage() {
  const { sha = '' } = useParams();
  const [params, setParams] = useSearchParams();
  const overview = useOverview();
  const github = overview?.github !== false;
  const run = params.get('run');
  const attempt = params.get('attempt');
  const q = new URLSearchParams();
  if (run) q.set('run', run);
  if (attempt) q.set('attempt', attempt);
  const [interval, setIntervalMs] = useState(15000);
  const { data, error, loading } = usePoll<DeploymentDetail>(`/deployments/${encodeURIComponent(sha)}${q.size ? `?${q}` : ''}`, interval);
  const { request } = useActions();
  const [dialog, setDialog] = useState<'deploy' | 'rollback' | null>(null);
  const [deployIdx, setDeployIdx] = useState(0);

  useEffect(() => {
    const active =
      !!data && (ACTIVE.has(data.summary.status) || (!!data.run && data.run.status !== 'completed') || data.deploys.some((d) => d.outcome === 'running'));
    setIntervalMs(active ? 4000 : 20000);
  }, [data]);

  useEffect(() => setDeployIdx(0), [sha]);

  if (loading && !data) {
    return (
      <div className="space-y-4">
        <div className="skeleton h-4 w-28" />
        <div className="space-y-3 rounded-xl border border-gray-200 bg-white p-6">
          <div className="skeleton h-4 w-24" />
          <div className="skeleton h-7 w-2/3" />
          <div className="skeleton h-3.5 w-1/2" />
        </div>
        <div className="skeleton h-20 w-full" />
        <div className="skeleton h-40 w-full" />
      </div>
    );
  }
  if (error && !data) return <div className="py-16 text-center text-sm text-red-600">{error}</div>;
  if (!data) return null;

  const s = data.summary;
  const deploy: DeployRecord | undefined = data.deploys[deployIdx] ?? data.deploys[0];
  const failedJobs = data.jobs.filter((j) => j.failures.length > 0 || j.conclusion === 'failure');
  const failedStage = deploy?.stages.find((x) => x.state === 'failed');
  const runActive = !!data.run && data.run.status !== 'completed';
  const latestAttempt = data.run ? (data.runs.find((r) => r.id === data.run!.id)?.attempt ?? data.run.attempt) : 0;
  const attempts = Array.from({ length: latestAttempt }, (_, i) => i + 1);
  const link = commitUrl(overview?.githubRepo, s.sha);
  const branch = overview?.branch ?? '';
  const ciCheck = overview?.ciCheck ?? '';
  const gate = gateName(ciCheck);

  return (
    <>
      <Link to="/" className="mb-4 inline-flex items-center gap-1 text-sm text-gray-500 hover:text-gray-900">
        <ArrowLeft className="size-4" /> Deployments
      </Link>

      <div className="mb-4 rounded-xl border border-gray-200 bg-white p-6">
        <div className="flex flex-wrap items-start gap-4">
          <div className="min-w-0 flex-1">
            <DeployStatus status={s.status} className="text-base" />
            <h1 className="mt-2 break-words text-2xl font-semibold tracking-[-0.02em]">{s.message || short(s.sha)}</h1>
            <div className="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-gray-500">
              {link ? (
                <a href={link} target="_blank" rel="noreferrer" className="mono hover:underline" title={s.sha}>
                  {short(s.sha)}
                </a>
              ) : (
                <span className="mono" title={s.sha}>
                  {short(s.sha)}
                </span>
              )}
              {s.author && <span>{s.author}</span>}
              {s.committedAt && <span title={clock(s.committedAt)}>committed {ago(s.committedAt)}</span>}
              <span>{s.statusDetail}</span>
              <span className="mono text-xs">{data.imageAvailable ? `${imageRef(overview?.imageName, s.tag)} on this Mac` : 'no image on this Mac'}</span>
              {deploy?.startedAt && <span>deployed {clock(deploy.startedAt)}</span>}
            </div>
          </div>
          <div className="flex flex-wrap gap-2">
            {github && data.run && runActive && (
              <Button
                size="sm"
                variant="destructive"
                onClick={() =>
                  request({
                    type: 'run-cancel',
                    params: { runId: data.run!.id },
                    title: `Cancel run ${data.run!.id}?`,
                    body: (
                      <>
                        Runs <code className="mono">gh run cancel {data.run!.id}</code> ({data.run!.workflow}). Use it for a stale or stuck run; the commit will not deploy
                        until its {gate} passes on a new run.
                      </>
                    ),
                    confirm: 'confirm',
                    danger: true,
                    cta: 'Cancel run',
                  })
                }
              >
                <Square /> Cancel run
              </Button>
            )}
            {github && data.run && !runActive && data.run.conclusion !== 'success' && (
              <Button
                size="sm"
                variant="outline"
                onClick={() =>
                  request({
                    type: 'run-rerun-failed',
                    params: { runId: data.run!.id },
                    title: 'Re-run the failed jobs?',
                    body: (
                      <>
                        Runs <code className="mono">gh run rerun {data.run!.id} --failed</code> ({data.run!.workflow}). If CI runs on this Mac's runners, they must be up
                        for it to start (the CI runners page).
                      </>
                    ),
                    confirm: 'confirm',
                    cta: 'Re-run failed jobs',
                  })
                }
              >
                <RefreshCcw /> Re-run failed
              </Button>
            )}
            {!s.isLive && data.imageAvailable && (
              <Button size="sm" variant="outline" onClick={() => setDialog('rollback')}>
                <RotateCcw /> Roll back to this
              </Button>
            )}
            {!s.isLive && DEPLOYABLE.has(s.status) && (
              <Button size="sm" onClick={() => setDialog('deploy')}>
                <Upload /> Deploy this commit
              </Button>
            )}
          </div>
        </div>

        {s.notes.map((n) => (
          <p key={n} className="mt-3 rounded-lg bg-amber-50 px-3 py-2 text-sm text-amber-900">
            {n}
          </p>
        ))}
        {data.incidents.map((i) => (
          <Link
            key={i.file}
            to={`/production?incident=${encodeURIComponent(i.file)}`}
            className="mt-3 flex items-center gap-2 rounded-lg bg-red-50 px-3 py-2 text-sm text-red-800 hover:underline"
          >
            <FileWarning className="size-4 shrink-0" /> Incident: {i.stage} at {clock(i.at)} {i.sent ? '(filed)' : '(waiting to be filed on GitHub)'}
          </Link>
        ))}
      </div>

      <Pipeline data={data} deploy={deploy} github={github} ciCheck={ciCheck} />

      {(failedJobs.length > 0 || failedStage || deploy?.error) && (
        <Section title={`What went wrong${data.run && attempts.length > 1 ? ` (attempt ${data.run.attempt} of ${attempts.length})` : ''}`}>
          <div className="space-y-4 p-5">
            {failedJobs.map((j) => (
              <div key={j.id}>
                <div className="mb-2 text-sm font-medium">
                  {j.name} <span className="font-normal text-gray-500">— {j.conclusion ?? j.status}</span>
                </div>
                {j.failures.length ? <FailureList failures={j.failures} /> : <p className="text-sm text-gray-500">No failing test or error line found; open the job's log below.</p>}
              </div>
            ))}
            {(failedStage || deploy?.error) && (
              <div>
                <div className="mb-2 text-sm font-medium">hb deploy {failedStage ? `— stopped at ${failedStage.label}` : ''}</div>
                {deploy?.error && <p className="mono rounded-lg border border-red-200 bg-red-50 px-4 py-2.5 text-sm text-red-900">{deploy.error}</p>}
              </div>
            )}
          </div>
        </Section>
      )}

      {github && (
        <Section
          title="CI"
          aside={
            data.runs.length > 0 && (
              <div className="flex flex-wrap items-center gap-2 text-xs">
                <select
                  aria-label="Workflow run"
                  className="h-8 max-w-[22rem] rounded-md border border-gray-300 bg-white px-2"
                  value={data.run?.id ?? ''}
                  onChange={(e) => setParams({ run: e.target.value })}
                >
                  {data.runs.map((r) => (
                    <option key={r.id} value={r.id}>
                      {r.workflow} · {r.event === 'push' ? `push to ${r.branch}` : `${r.event} (${r.branch})`} · {r.conclusion ?? r.status.replace('_', ' ')} · {ago(r.createdAt)}
                    </option>
                  ))}
                </select>
                {attempts.length > 1 && (
                  <select
                    aria-label="Attempt"
                    className="h-8 rounded-md border border-gray-300 bg-white px-2"
                    value={data.run?.attempt}
                    onChange={(e) => setParams({ run: String(data.run!.id), attempt: e.target.value })}
                  >
                    {attempts.map((a) => (
                      <option key={a} value={a}>
                        attempt {a}
                      </option>
                    ))}
                  </select>
                )}
                {data.run && (
                  <a href={data.run.url} target="_blank" rel="noreferrer" className="inline-flex items-center gap-1 text-gray-500 hover:underline">
                    GitHub <ExternalLink className="size-3" />
                  </a>
                )}
              </div>
            )
          }
        >
          {data.jobs.length === 0 ? (
            <p className="px-5 py-6 text-sm text-gray-500">{data.run ? 'No jobs yet: the run is waiting for a runner or a concurrency group.' : 'No CI run found for this commit.'}</p>
          ) : (
            <ul className="divide-y divide-gray-100">
              {[...failedJobs, ...data.jobs.filter((j) => !failedJobs.includes(j))].map((j) => (
                <JobRow key={j.id} job={j} defaultOpen={j.conclusion === 'failure' || j.status === 'in_progress'} />
              ))}
            </ul>
          )}
        </Section>
      )}

      <Section
        title="Deploy"
        aside={
          data.deploys.length > 1 && (
            <select
              aria-label="Deploy attempt"
              className="h-8 rounded-md border border-gray-300 bg-white px-2 text-xs"
              value={deployIdx}
              onChange={(e) => setDeployIdx(Number(e.target.value))}
            >
              {data.deploys.map((d, i) => (
                <option key={i} value={i}>
                  {d.source === 'action' ? 'from hb dash or an agent' : 'by the watcher'} · {d.outcome} · {clock(d.startedAt)}
                </option>
              ))}
            </select>
          )
        }
      >
        {deploy && deploy.stages.length > 0 ? (
          <>
            <div className="flex flex-wrap items-center gap-2 border-b border-gray-100 px-5 py-2.5 text-xs text-gray-500">
              <Server className="size-3.5" />
              {deploySource(deploy)} · {deploy.outcome}
              {deploy.stages.every((x) => !x.startedAt) && ' · per-stage times were not recorded'}
            </div>
            <StageList stages={deploy.stages} />
          </>
        ) : (
          <p className="px-5 py-6 text-sm text-gray-500">
            {deploy && (deploy.outcome === 'running' || deploy.outcome === 'ci-pending') ? 'hb deploy has started but has not reached its first stage yet.' : deployNote(data, branch, gate)}
          </p>
        )}
      </Section>

      {dialog === 'deploy' && (
        <DeploySheet
          initialSha={s.sha}
          checkNote={checkNote(s.check, overview)}
          onClose={() => setDialog(null)}
        />
      )}
      {dialog === 'rollback' && <RollbackSheet initialTag={s.tag} onClose={() => setDialog(null)} />}
    </>
  );
}
