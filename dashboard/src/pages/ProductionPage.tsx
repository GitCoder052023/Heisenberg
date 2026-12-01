import { Activity, FileText, Pause, Play, Power, PowerOff, RotateCcw, ShieldCheck, Stethoscope, X } from 'lucide-react';
import { useEffect, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { useActions } from '../components/Actions.tsx';
import { RollbackSheet } from '../components/Dialogs.tsx';
import { useOverview } from '../components/Layout.tsx';
import { Empty, PageHeader, Panel, PanelSkeleton, Row } from '../components/Page.tsx';
import { ColorTag } from '../components/Status.tsx';
import { Button } from '../components/ui.tsx';
import { usePoll } from '../lib/api.ts';
import { ago, clock, gateName, imageRef, short } from '../lib/format.ts';
import type { ProductionState } from '../lib/types.ts';

/** Incident reports are markdown; shown as written, not rendered. */
function IncidentViewer({ file, onClose }: { file: string; onClose: () => void }) {
  const { data, error } = usePoll<{ file: string; text: string }>(`/incidents/${encodeURIComponent(file)}`, 0);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === 'Escape' && !document.querySelector('[role=dialog]') && onClose();
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, [onClose]);

  return (
    <aside aria-label="Incident report" className="fixed inset-y-0 right-0 z-40 flex w-full max-w-[760px] flex-col border-l border-gray-200 bg-white shadow-2xl">
      <header className="flex items-center gap-3 border-b border-gray-200 px-5 py-4">
        <FileText className="size-5 shrink-0 text-gray-500" />
        <h2 className="mono min-w-0 flex-1 truncate text-sm font-semibold">{file}</h2>
        <Button size="icon-sm" variant="ghost" onClick={onClose} aria-label="Close">
          <X />
        </Button>
      </header>
      <div className="flex-1 overflow-auto p-5">
        {error && <p className="text-sm text-red-600">{error}</p>}
        {!data && !error && <PanelSkeleton rows={8} />}
        {data && <pre className="log whitespace-pre-wrap break-words text-gray-800">{data.text}</pre>}
      </div>
    </aside>
  );
}

export function ProductionPage() {
  const { data: p, error, refresh } = usePoll<ProductionState>('/production', 5000);
  const { request } = useActions();
  const overview = useOverview();
  const imageName = overview?.imageName;
  const [rollback, setRollback] = useState<{ tag?: string } | null>(null);
  const [params, setParams] = useSearchParams();
  const incident = params.get('incident');

  const header = (
    <PageHeader
      title="Production"
      subtitle={p ? `What hb's state says is serving ${p.domain || p.app}, and the controls hb offers.` : "What hb's state says is serving, and the controls hb offers."}
      actions={
        p && (
          <>
            <Button size="sm" variant="outline" onClick={() => request({ type: 'status', title: '', confirm: 'none', cta: '' })}>
              <Activity /> Status
            </Button>
            <Button size="sm" variant="outline" onClick={() => request({ type: 'doctor', title: '', confirm: 'none', cta: '' })}>
              <Stethoscope /> Doctor
            </Button>
            <Button
              size="sm"
              variant="outline"
              onClick={() =>
                request({
                  type: 'verify',
                  title: 'Verify the deployment',
                  body: (
                    <>
                      Runs <code className="mono">hb verify</code>: the whole path from the internet to the app, the stack, and this Mac's exposure. Read-only.
                    </>
                  ),
                  options: [{ key: 'local', label: <><code className="mono">--local</code> <span className="text-gray-500">check this Mac only, not the public hostname</span></> }],
                  confirm: 'confirm',
                  cta: 'Verify',
                })
              }
            >
              <ShieldCheck /> Verify
            </Button>
            {p.autodeployPaused ? (
              <Button
                size="sm"
                variant="outline"
                onClick={() =>
                  request({
                    type: 'autodeploy-resume',
                    title: 'Resume auto-deploy?',
                    body: (
                      <>
                        Runs <code className="mono">hb watch resume</code>. On its next poll the watcher deploys the newest commit on {p.branch || 'the deploy branch'} if
                        it is not live, {overview?.ciCheck ? `has passed its ${gateName(overview.ciCheck)}, ` : ''}and is not marked failed.
                      </>
                    ),
                    confirm: 'confirm',
                    cta: 'Resume',
                  })
                }
              >
                <Play /> Resume auto-deploy
              </Button>
            ) : (
              <Button size="sm" variant="outline" onClick={() => request({ type: 'autodeploy-pause', title: '', confirm: 'none', cta: '' })}>
                <Pause /> Pause auto-deploy
              </Button>
            )}
            {p.offline ? (
              <Button
                size="sm"
                variant="outline"
                onClick={() =>
                  request({
                    type: 'online',
                    title: `Bring ${p.app} back online?`,
                    body: (
                      <>
                        Runs <code className="mono">hb resume</code>: starts the tunnel again so {p.domain || 'the public hostname'} reaches this Mac, and ends the planned
                        downtime.
                      </>
                    ),
                    confirm: 'confirm',
                    cta: 'Bring it online',
                  })
                }
              >
                <Power /> Bring online
              </Button>
            ) : (
              <Button
                size="sm"
                variant="outline"
                onClick={() =>
                  request({
                    type: 'offline',
                    title: `Take ${p.app} offline?`,
                    body: (
                      <>
                        Runs <code className="mono">hb pause</code>: planned downtime. The tunnel stops, so {p.domain || 'the public hostname'} no longer reaches this Mac,
                        and the watcher stops deploying. The app keeps running locally. Bring it back with "Bring online".
                      </>
                    ),
                    confirm: 'type',
                    phrase: p.app,
                    danger: true,
                    cta: 'Take it offline',
                  })
                }
              >
                <PowerOff /> Take offline
              </Button>
            )}
            <Button size="sm" variant="destructive" onClick={() => setRollback({})}>
              <RotateCcw /> Roll back
            </Button>
          </>
        )
      }
    />
  );

  if (!p) {
    return (
      <>
        {header}
        {error ? (
          <div className="py-16 text-center text-sm text-red-600">{error}</div>
        ) : (
          <div className="grid gap-6 lg:grid-cols-2">
            {['Release', 'Health', 'Containers', 'Images on this Mac'].map((t) => (
              <Panel key={t} title={t}>
                <PanelSkeleton />
              </Panel>
            ))}
          </div>
        )}
      </>
    );
  }

  const ready = p.health.ready.startsWith('200');
  const pub = p.health.public.startsWith('200');
  const branchMoved = !!p.currentSha && !!p.branchSha && p.currentSha !== p.branchSha;

  return (
    <>
      {header}

      {p.offline && (
        <div className="mb-6 flex items-center gap-3 rounded-xl border border-red-200 bg-red-50 px-5 py-3 text-sm text-red-900">
          <PowerOff className="size-4 shrink-0" />
          {p.app} is offline on purpose (hb pause): {p.domain || 'the public hostname'} does not reach this Mac until it is brought back online.
        </div>
      )}

      <div className="grid gap-6 lg:grid-cols-2">
        <Panel title="Release">
          <dl className="divide-y divide-gray-50">
            <Row label="Live">
              {p.currentTag ? (
                <>
                  <Link to={`/deployments/${p.currentSha || p.currentTag}`} className="mono hover:underline">
                    {imageRef(imageName, p.currentTag)}
                  </Link>
                  <div className="text-gray-500">{p.currentMessage}</div>
                </>
              ) : (
                <span className="text-gray-500">nothing deployed yet</span>
              )}
            </Row>
            <Row label="Serving as">
              <ColorTag color={p.activeColor} />
              <span className="ml-3 text-xs text-gray-500">
                blue: <span className="mono">{p.colorTags.blue || '—'}</span> · green: <span className="mono">{p.colorTags.green || '—'}</span>
              </span>
            </Row>
            <Row label="Deployed">
              <span className="tabular">{clock(p.deployedAt)}</span> <span className="text-gray-500">({ago(p.deployedAt)})</span>
            </Row>
            <Row label="Previous">
              <span className="mono">{p.previousTag || '—'}</span> <span className="text-xs text-gray-500">what a plain rollback goes back to</span>
            </Row>
            <Row label="Last good">
              <span className="mono">{p.lastGoodTag || '—'}</span> <span className="text-xs text-gray-500">what an automatic revert goes back to</span>
            </Row>
            <Row label={`origin/${p.branch || 'branch'}`}>
              <span className="mono">{short(p.branchSha) || '—'}</span>
              {branchMoved && <span className="ml-2 text-xs text-amber-700">not what is live (newer commits waiting, or right after a rollback)</span>}
            </Row>
            <Row label="Auto-deploy">
              {p.autodeployPaused ? <span className="text-amber-700">paused {p.autodeployPaused}</span> : p.watcherLoaded ? 'active' : <span className="text-amber-700">watcher not loaded (hb agents install)</span>}
            </Row>
            <Row label="Deploy lock">{p.deployLock ? <span className="text-amber-700">held: a deploy or rollback is running</span> : 'free'}</Row>
          </dl>
        </Panel>

        <Panel title="Health">
          <dl className="divide-y divide-gray-50">
            <Row label="Readiness">
              <span className={ready ? 'text-emerald-700' : 'text-red-700'}>{ready ? 'ready' : 'NOT READY'}</span>
              <div className="mono truncate text-xs text-gray-500">{p.health.ready}</div>
            </Row>
            <Row label="Public">
              {p.offline ? (
                <span className="text-gray-600">offline on purpose</span>
              ) : (
                <span className={pub ? 'text-emerald-700' : 'text-red-700'}>{pub ? 'answering' : 'not answering'}</span>
              )}
              <div className="mono truncate text-xs text-gray-500">
                {p.domain ? `${p.domain} → ` : ''}
                {p.health.public}
              </div>
            </Row>
            <Row label="Docker">{p.dockerUp ? 'running' : <span className="text-red-700">not answering: production is down</span>}</Row>
          </dl>
        </Panel>

        <Panel title="Containers">
          {p.containers.length === 0 ? (
            <Empty>No containers found for this app.</Empty>
          ) : (
            <ul className="divide-y divide-gray-50 text-sm">
              {p.containers.map((c) => (
                <li key={c.name} className="grid grid-cols-[1fr_auto] gap-2 px-5 py-2.5">
                  <div className="min-w-0">
                    <div className="flex min-w-0 items-center gap-2">
                      <span className="mono truncate">{c.name}</span>
                      {c.service && <span className="shrink-0 rounded bg-gray-100 px-1.5 text-xs text-gray-600">{c.service}</span>}
                    </div>
                    <div className="mono truncate text-xs text-gray-500">{c.image}</div>
                  </div>
                  <div className={`text-right text-xs ${c.state === 'running' ? 'text-emerald-700' : 'text-red-700'}`}>{c.status}</div>
                </li>
              ))}
            </ul>
          )}
        </Panel>

        <Panel title="Images on this Mac" aside={<span className="text-xs text-gray-500">what a rollback can use</span>}>
          {p.images.length === 0 ? (
            <Empty>No release images on this Mac.</Empty>
          ) : (
            <ul className="divide-y divide-gray-50 text-sm">
              {p.images.map((i) => (
                <li key={i.tag} className="flex items-center gap-3 px-5 py-2">
                  <Link to={`/deployments/${i.tag}`} className="mono min-w-0 truncate hover:underline">
                    {imageRef(imageName, i.tag)}
                  </Link>
                  {i.tag === p.currentTag && <span className="rounded bg-emerald-100 px-1.5 text-xs text-emerald-800">live</span>}
                  {i.tag === p.lastGoodTag && i.tag !== p.currentTag && <span className="rounded bg-gray-100 px-1.5 text-xs">last good</span>}
                  <span className="tabular ml-auto text-xs text-gray-500">
                    {i.created} · {i.size}
                  </span>
                  {i.tag !== p.currentTag && (
                    <Button size="xs" variant="ghost" onClick={() => setRollback({ tag: i.tag })} aria-label={`Roll back to ${i.tag}`} title={`Roll back to ${i.tag}`}>
                      <RotateCcw />
                    </Button>
                  )}
                </li>
              ))}
            </ul>
          )}
        </Panel>

        <Panel title="Failed releases" aside={<span className="text-xs text-gray-500">the watcher will not redeploy these</span>}>
          {p.failedReleases.length === 0 ? (
            <Empty>None.</Empty>
          ) : (
            <ul className="divide-y divide-gray-50 text-sm">
              {p.failedReleases.map((f) => (
                <li key={f.tag} className="flex items-center gap-3 px-5 py-2">
                  <Link to={`/deployments/${f.tag}`} className="mono hover:underline">
                    {f.tag}
                  </Link>
                  <span className="rounded bg-red-50 px-1.5 text-xs text-red-800">{f.gate}</span>
                  <span className="tabular ml-auto text-xs text-gray-500">{clock(f.at)}</span>
                </li>
              ))}
            </ul>
          )}
        </Panel>

        <Panel title="Incidents" aside={p.pendingIncidentReports > 0 && <span className="text-xs text-amber-700">{p.pendingIncidentReports} waiting to be filed on GitHub</span>}>
          {p.incidents.length === 0 ? (
            <Empty>None.</Empty>
          ) : (
            <ul className="divide-y divide-gray-50 text-sm">
              {p.incidents.map((i) => (
                <li key={i.file}>
                  <button
                    type="button"
                    className={`flex w-full items-center gap-3 px-5 py-2 text-left hover:bg-gray-50 ${incident === i.file ? 'bg-gray-50' : ''}`}
                    onClick={() => setParams({ incident: i.file })}
                  >
                    <span className="mono">{i.tag}</span>
                    <span className="rounded bg-red-50 px-1.5 text-xs text-red-800">{i.stage}</span>
                    <span className={`text-xs ${i.sent ? 'text-gray-500' : 'text-amber-700'}`}>{i.sent ? 'filed' : 'waiting to be filed'}</span>
                    <span className="tabular ml-auto text-xs text-gray-500">{clock(i.at)}</span>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </Panel>
      </div>

      {rollback && (
        <RollbackSheet
          initialTag={rollback.tag}
          onClose={() => {
            setRollback(null);
            void refresh();
          }}
        />
      )}
      {incident && <IncidentViewer file={incident} onClose={() => setParams({})} />}
    </>
  );
}
