import { CheckCircle2, Cpu, ExternalLink, Play, RefreshCcw, Server, Square, Terminal, XCircle } from 'lucide-react';
import { Link } from 'react-router-dom';
import { useActions } from '../components/Actions.tsx';
import { useOverview } from '../components/Layout.tsx';
import { Empty, PageHeader, Panel, PanelSkeleton } from '../components/Page.tsx';
import { Button } from '../components/ui.tsx';
import { usePoll } from '../lib/api.ts';
import { ago, clock, short } from '../lib/format.ts';
import type { QueuedRun, RunnerInfo, RunnersState } from '../lib/types.ts';

function RunnerCard({ r }: { r: RunnerInfo }) {
  const online = r.githubStatus === 'online';
  return (
    <section className="overflow-hidden rounded-xl border border-gray-200 bg-white">
      <div className="flex items-center gap-3 border-b border-gray-100 px-5 py-3">
        <span className={`size-2.5 shrink-0 rounded-full ${online ? (r.busy ? 'pulse bg-amber-500' : 'bg-emerald-500') : 'bg-gray-300'}`} aria-hidden />
        <h2 className="mono min-w-0 truncate text-sm font-semibold">{r.name}</h2>
        <span className="ml-auto shrink-0 rounded bg-gray-100 px-1.5 py-px text-xs text-gray-600">{r.kind === 'linux' ? 'Linux container' : 'macOS, native'}</span>
      </div>
      <dl className="grid gap-2 px-5 py-4 text-sm">
        <div className="font-medium">{online ? (r.busy ? 'Busy' : 'Idle') : r.githubStatus === 'absent' ? 'Not registered with GitHub' : 'Offline'}</div>
        <div className="text-gray-600">{r.localState}</div>
        {r.currentJob && (
          <div className="rounded-lg bg-gray-50 px-3 py-2 text-xs text-gray-600">
            Last job from its diagnostics: <span className="font-medium text-gray-900">{r.currentJob.name}</span> · started {ago(r.currentJob.startedAt)} ·{' '}
            {r.currentJob.finished ? `finished (${r.currentJob.result ?? '?'})` : <span className="text-amber-700">still running</span>}
          </div>
        )}
      </dl>
    </section>
  );
}

function QueueRow({ q }: { q: QueuedRun }) {
  const { request } = useActions();
  const done = q.status === 'completed';
  return (
    <li className={`flex flex-wrap items-center gap-3 px-5 py-3 text-sm ${q.stale ? 'bg-orange-50/60' : ''}`}>
      <Cpu className={`size-4 shrink-0 ${q.status === 'in_progress' ? 'text-amber-600' : 'text-gray-400'}`} />
      <div className="min-w-0 flex-1">
        <div className="truncate font-medium">{q.title}</div>
        <div className="text-xs text-gray-500">
          {q.workflow} · {q.event} · {q.branch} ·{' '}
          <Link className="mono hover:underline" to={`/deployments/${q.headSha}?run=${q.id}`}>
            {short(q.headSha)}
          </Link>{' '}
          · <span className="tabular">{q.status.replace('_', ' ')} for {q.ageMinutes}m</span> · {q.reason}
        </div>
      </div>
      {q.stale && <span className="rounded-full bg-orange-100 px-2 py-0.5 text-xs font-medium text-orange-800">stale</span>}
      <a href={q.url} target="_blank" rel="noreferrer" className="text-gray-400 hover:text-gray-700" aria-label="Open on GitHub">
        <ExternalLink className="size-4" />
      </a>
      {done && q.conclusion !== 'success' && (
        <Button
          size="xs"
          variant="outline"
          onClick={() =>
            request({
              type: 'run-rerun-failed',
              params: { runId: q.id },
              title: `Re-run the failed jobs of run ${q.id}?`,
              body: (
                <>
                  {q.title} ({q.workflow}, {short(q.headSha)}). Runs <code className="mono">gh run rerun {q.id} --failed</code>.
                </>
              ),
              confirm: 'confirm',
              cta: 'Re-run failed jobs',
            })
          }
        >
          <RefreshCcw /> Re-run
        </Button>
      )}
      {!done && (
        <Button
          size="xs"
          variant="destructive"
          onClick={() =>
            request({
              type: 'run-cancel',
              params: { runId: q.id },
              title: `Cancel run ${q.id}?`,
              body: (
                <>
                  {q.title} ({q.workflow}, {q.branch}, {short(q.headSha)}), {q.status.replace('_', ' ')} for {q.ageMinutes} minutes. Runs{' '}
                  <code className="mono">gh run cancel {q.id}</code>.
                </>
              ),
              confirm: 'type',
              phrase: String(q.id),
              danger: true,
              cta: 'Cancel run',
            })
          }
        >
          Cancel
        </Button>
      )}
    </li>
  );
}

export function RunnersPage() {
  const overview = useOverview();
  const { data, error } = usePoll<RunnersState>('/runners', 5000);
  const { request } = useActions();
  const anyOnline = data?.runners.some((r) => r.githubStatus === 'online') ?? false;
  const anyBusy = data?.runners.some((r) => r.busy) ?? false;

  return (
    <>
      <PageHeader
        title="CI runners"
        subtitle="Self-hosted GitHub Actions runners on this Mac. hb watch starts them while GitHub has work queued and stops them once they have been idle a while."
        actions={
          data?.enabled && (
            <>
              <Button size="sm" variant="ghost" onClick={() => request({ type: 'runners-status', title: '', confirm: 'none', cta: '' })}>
                <Terminal /> Status
              </Button>
              <Button
                size="sm"
                variant={anyOnline ? 'outline' : 'dark'}
                onClick={() =>
                  request({
                    type: 'runners-up',
                    title: 'Start the CI runners?',
                    body: (
                      <>
                        Runs <code className="mono">hb runners up</code>. They pick up whatever is queued, oldest first: check the queue below for stale runs before
                        starting.
                      </>
                    ),
                    confirm: 'confirm',
                    cta: 'Start runners',
                  })
                }
              >
                <Play /> Start
              </Button>
              <Button
                size="sm"
                variant="outline"
                disabled={!anyOnline && data.runners.length > 0}
                onClick={() =>
                  request({
                    type: 'runners-down',
                    title: 'Stop the CI runners?',
                    body: (
                      <>
                        Runs <code className="mono">hb runners down</code>.
                        {anyBusy
                          ? ' A runner is BUSY: the job it is running will fail and its run will need a re-run.'
                          : ' Nothing runs CI on this Mac until they are started again (hb watch starts them when work is queued).'}
                      </>
                    ),
                    confirm: 'confirm',
                    danger: anyBusy,
                    cta: 'Stop runners',
                  })
                }
              >
                <Square /> Stop
              </Button>
            </>
          )
        }
      />

      {!data && !error && (
        <div className="grid gap-6 md:grid-cols-2">
          {[0, 1].map((i) => (
            <Panel key={i} title="Runner">
              <PanelSkeleton rows={3} />
            </Panel>
          ))}
        </div>
      )}
      {!data && error && <div className="py-16 text-center text-sm text-red-600">{error}</div>}

      {data && !data.enabled && (
        <section className="flex flex-col items-center rounded-xl border border-dashed border-gray-300 bg-white px-6 py-16 text-center">
          <span className="mb-4 flex size-10 items-center justify-center rounded-full bg-gray-100 text-gray-500">
            <Server className="size-5" />
          </span>
          <h2 className="font-semibold">Self-hosted runners are off</h2>
          <p className="mt-2 max-w-md text-sm leading-relaxed text-gray-500">
            CI runs wherever GitHub runs it. To run it on this Mac instead, set <code className="mono rounded bg-gray-100 px-1 text-gray-800">runners.enabled</code> to{' '}
            <code className="mono rounded bg-gray-100 px-1 text-gray-800">true</code> in <code className="mono rounded bg-gray-100 px-1 text-gray-800">heisenberg.json</code>
            {overview?.github === false ? ', and configure a GitHub repository first' : ''}, then restart hb dash.
          </p>
        </section>
      )}

      {data?.enabled && (
        <div className="grid gap-6">
          {data.alerts.length > 0 && (
            <ul className="space-y-1 rounded-xl border border-amber-200 bg-amber-50 px-5 py-3 text-sm text-amber-900">
              {data.alerts.map((a) => (
                <li key={a}>{a}</li>
              ))}
            </ul>
          )}

          {data.runners.length === 0 ? (
            <Panel title="Runners">
              <Empty>No runners are set up on this Mac yet.</Empty>
            </Panel>
          ) : (
            <div className="grid gap-6 md:grid-cols-2">
              {data.runners.map((r) => (
                <RunnerCard key={r.name} r={r} />
              ))}
            </div>
          )}
          {data.idleSince && (
            <p className="-mt-3 text-xs text-gray-500">
              Idle since <span className="tabular">{clock(data.idleSince)}</span> ({ago(data.idleSince)}).
            </p>
          )}

          <Panel title="Queue" aside={<span className="text-xs text-gray-500">every run that has not finished, oldest first</span>}>
            {data.queue.length === 0 ? (
              <Empty>Nothing queued or running.</Empty>
            ) : (
              <ul className="divide-y divide-gray-50">
                {data.queue.map((q) => (
                  <QueueRow key={q.id} q={q} />
                ))}
              </ul>
            )}
          </Panel>

          <Panel title="Host guard" aside={<span className="text-xs text-gray-500">a runner refuses a job unless these hold</span>}>
            {data.guards.length === 0 ? (
              <Empty>No guards reported.</Empty>
            ) : (
              <ul className="divide-y divide-gray-50 text-sm">
                {data.guards.map((g) => (
                  <li key={g.label} className="flex flex-wrap items-center gap-x-3 gap-y-1 px-5 py-2.5">
                    {g.ok ? <CheckCircle2 className="size-4 text-emerald-600" /> : <XCircle className="size-4 text-red-600" />}
                    <span className="font-medium">{g.label}</span>
                    <span className="text-gray-500">{g.detail}</span>
                  </li>
                ))}
              </ul>
            )}
          </Panel>
        </div>
      )}
    </>
  );
}
