import { GitCommitHorizontal, Info, RotateCcw, Search, Upload } from 'lucide-react';
import { useMemo, useState, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { DeploySheet, RollbackSheet } from '../components/Dialogs.tsx';
import { useOverview } from '../components/Layout.tsx';
import { PageHeader } from '../components/Page.tsx';
import { ColorTag, DeployStatus } from '../components/Status.tsx';
import { Button } from '../components/ui.tsx';
import { usePoll } from '../lib/api.ts';
import { ago, clock, duration, short } from '../lib/format.ts';
import type { DeploymentStatus, DeploymentSummary, ProductionState } from '../lib/types.ts';

function Stat({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="min-w-0 px-5 py-4">
      <div className="text-xs font-medium text-gray-500">{label}</div>
      <div className="mt-1 truncate text-sm font-medium">{children}</div>
    </div>
  );
}

const FILTERS: { key: string; label: string; match: (s: DeploymentStatus) => boolean }[] = [
  { key: 'all', label: 'All', match: () => true },
  { key: 'active', label: 'In progress', match: (s) => s === 'queued' || s === 'ci_running' || s === 'deploying' },
  { key: 'ok', label: 'Live & ready', match: (s) => s === 'live' || s === 'superseded' || s === 'ci_passed' },
  { key: 'bad', label: 'Failed', match: (s) => s === 'ci_failed' || s === 'failed' || s === 'rolled_back' },
  { key: 'cancelled', label: 'Cancelled', match: (s) => s === 'cancelled' },
];

function DeploymentRow({ d }: { d: DeploymentSummary }) {
  const ci = d.ciStartedAt ? duration(d.ciStartedAt, d.ciCompletedAt) : null;
  const dep = d.deployStartedAt ? duration(d.deployStartedAt, d.deployCompletedAt) : null;
  const when = d.ciStartedAt ?? d.committedAt;
  return (
    <Link
      to={`/deployments/${d.sha}`}
      className="group grid grid-cols-[132px_1fr] items-center gap-x-5 px-5 py-4 transition-colors hover:bg-gray-50/80 md:grid-cols-[132px_1fr_140px_88px]"
    >
      <div>
        <DeployStatus status={d.status} />
        {d.isLive && (
          <span className="ml-[18px] mt-1 inline-block rounded-full bg-emerald-50 px-2 py-px text-[11px] font-medium text-emerald-700 ring-1 ring-emerald-200">
            Current
          </span>
        )}
      </div>
      <div className="min-w-0">
        <div className="truncate text-[15px] font-medium text-gray-900 group-hover:underline group-hover:decoration-gray-300 group-hover:underline-offset-4">
          {d.message || '(no message)'}
        </div>
        <div className="mt-1 flex min-w-0 items-center gap-1.5 text-[13px] text-gray-500">
          <GitCommitHorizontal className="size-3.5 shrink-0" />
          <span className="mono text-gray-600">{short(d.sha)}</span>
          {d.author && <span className="truncate">by {d.author}</span>}
          <span className="truncate text-gray-400">· {d.statusDetail}</span>
        </div>
        {d.notes.length > 0 && (
          <div className="mt-1 flex min-w-0 items-center gap-1.5 text-xs text-gray-400" title={d.notes.join('\n')}>
            <Info className="size-3 shrink-0" />
            <span className="truncate">{d.notes[0]}</span>
          </div>
        )}
      </div>
      <div className="tabular hidden space-y-0.5 text-[13px] md:block">
        {ci && (
          <div className="flex justify-end gap-2 text-gray-600">
            <span className="text-gray-400">CI</span>
            {ci}
          </div>
        )}
        {dep && (
          <div className="flex justify-end gap-2 text-gray-600">
            <span className="text-gray-400">Deploy</span>
            {dep}
          </div>
        )}
      </div>
      <div className="tabular hidden text-right text-[13px] text-gray-500 md:block" title={clock(when)}>
        {ago(when)}
      </div>
    </Link>
  );
}

function ListSkeleton() {
  return (
    <ul className="divide-y divide-gray-100">
      {Array.from({ length: 6 }, (_, i) => (
        <li key={i} className="grid grid-cols-[132px_1fr_96px] items-center gap-5 px-5 py-5">
          <div className="skeleton h-4 w-20" />
          <div className="space-y-2">
            <div className="skeleton h-4 w-2/3" />
            <div className="skeleton h-3 w-1/3" />
          </div>
          <div className="skeleton ml-auto h-3 w-12" />
        </li>
      ))}
    </ul>
  );
}

function StatsSkeleton() {
  return (
    <section className="mb-8 grid grid-cols-2 overflow-hidden rounded-xl border border-gray-200 bg-white sm:grid-cols-3 lg:grid-cols-6">
      {Array.from({ length: 6 }, (_, i) => (
        <div key={i} className="space-y-2 px-5 py-4">
          <div className="skeleton h-3 w-14" />
          <div className="skeleton h-4 w-20" />
        </div>
      ))}
    </section>
  );
}

export function DeploymentsPage() {
  const overview = useOverview();
  const { data, error, loading } = usePoll<DeploymentSummary[]>('/deployments', 6000);
  const { data: prod } = usePoll<ProductionState>('/production', 10000);
  const [dialog, setDialog] = useState<'deploy' | 'rollback' | null>(null);
  const [filter, setFilter] = useState('all');
  const [query, setQuery] = useState('');
  const live = data?.find((d) => d.isLive);

  const rows = useMemo(() => {
    const f = FILTERS.find((x) => x.key === filter) ?? FILTERS[0];
    const q = query.trim().toLowerCase();
    return (data ?? []).filter((d) => f.match(d.status) && (!q || d.sha.startsWith(q) || d.message.toLowerCase().includes(q) || d.author.toLowerCase().includes(q)));
  }, [data, filter, query]);

  const ready = prod?.health.ready.startsWith('200');
  const branch = overview?.branch || prod?.branch;

  return (
    <>
      <PageHeader
        title="Deployments"
        subtitle={
          branch
            ? (
                <>
                  Every commit on <span className="mono rounded bg-gray-100 px-1.5 py-0.5 text-gray-700">{branch}</span>, from{' '}
                  {overview?.github === false ? 'push' : 'CI'} to live.
                </>
              )
            : 'Every commit on the deploy branch, from CI to live.'
        }
        actions={
          <>
            <Button variant="outline" size="sm" onClick={() => setDialog('rollback')}>
              <RotateCcw /> Roll back
            </Button>
            <Button size="sm" onClick={() => setDialog('deploy')}>
              <Upload /> Deploy a commit
            </Button>
          </>
        }
      />

      {!prod && <StatsSkeleton />}
      {prod && (
        <section className="mb-8 grid grid-cols-2 divide-gray-100 overflow-hidden rounded-xl border border-gray-200 bg-white sm:grid-cols-3 lg:grid-cols-6 lg:divide-x">
          <Stat label="Live">
            {prod.currentTag ? (
              <>
                <Link to={`/deployments/${prod.currentSha || prod.currentTag}`} className="mono hover:underline">
                  {short(prod.currentTag)}
                </Link>{' '}
                <span className="font-normal text-gray-500">{live?.message ?? prod.currentMessage}</span>
              </>
            ) : (
              <span className="text-gray-500">nothing deployed yet</span>
            )}
          </Stat>
          <Stat label="Serving as">
            <ColorTag color={prod.activeColor} />
          </Stat>
          <Stat label="Deployed">
            <span className="tabular" title={clock(prod.deployedAt)}>
              {ago(prod.deployedAt)}
            </span>
          </Stat>
          <Stat label="Last good">
            <span className="mono">{short(prod.lastGoodTag) || '—'}</span>
          </Stat>
          <Stat label="Auto-deploy">
            {prod.autodeployPaused ? <span className="text-amber-700">Paused</span> : prod.watcherLoaded ? 'Active' : <span className="text-gray-500">Watcher not loaded</span>}
          </Stat>
          <Stat label="Health">
            {prod.offline ? (
              <span className="inline-flex items-center gap-1.5 text-gray-600">
                <span className="size-2 rounded-full bg-gray-400" />
                Offline (planned)
              </span>
            ) : !prod.currentTag ? (
              <span className="inline-flex items-center gap-1.5 text-gray-500">
                <span className="size-2 rounded-full bg-gray-300" />
                Nothing deployed
              </span>
            ) : (
              <span className={`inline-flex items-center gap-1.5 ${ready ? 'text-emerald-700' : 'text-red-700'}`}>
                <span className={`size-2 rounded-full ${ready ? 'bg-emerald-500' : 'bg-red-500'}`} />
                {ready ? 'Ready' : 'Not ready'}
              </span>
            )}
          </Stat>
        </section>
      )}

      <div className="mb-3 flex flex-wrap items-center gap-3">
        <div className="flex flex-wrap rounded-lg border border-gray-200 bg-white p-0.5 text-[13px]" role="tablist" aria-label="Filter deployments">
          {FILTERS.map((f) => {
            const count = (data ?? []).filter((d) => f.match(d.status)).length;
            return (
              <button
                key={f.key}
                type="button"
                role="tab"
                aria-selected={filter === f.key}
                onClick={() => setFilter(f.key)}
                className={`rounded-md px-3 py-1.5 transition-colors ${filter === f.key ? 'bg-gray-900 text-white' : 'text-gray-600 hover:text-gray-900'}`}
              >
                {f.label}
                {data && <span className={`tabular ml-1.5 ${filter === f.key ? 'text-gray-300' : 'text-gray-400'}`}>{count}</span>}
              </button>
            );
          })}
        </div>
        <label className="relative ml-auto w-full sm:w-64">
          <span className="sr-only">Search commits</span>
          <Search className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-gray-400" />
          <input
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="Search commits"
            className="h-9 w-full rounded-lg border border-gray-200 bg-white pl-9 pr-3 text-sm outline-none placeholder:text-gray-400 focus:border-gray-400"
          />
        </label>
      </div>

      <section className="overflow-hidden rounded-xl border border-gray-200 bg-white">
        {loading && !data && <ListSkeleton />}
        {error && !data && <div className="px-5 py-10 text-center text-sm text-red-600">{error}</div>}
        {data && rows.length === 0 && (
          <div className="px-5 py-10 text-center text-sm text-gray-500">{data.length === 0 ? 'No commits on the deploy branch yet.' : 'No deployments match.'}</div>
        )}
        <ul className="divide-y divide-gray-100">
          {rows.map((d) => (
            <li key={d.sha} className={d.isLive ? 'bg-emerald-50/30' : ''}>
              <DeploymentRow d={d} />
            </li>
          ))}
        </ul>
      </section>

      {dialog === 'deploy' && <DeploySheet onClose={() => setDialog(null)} />}
      {dialog === 'rollback' && <RollbackSheet onClose={() => setDialog(null)} />}
    </>
  );
}
