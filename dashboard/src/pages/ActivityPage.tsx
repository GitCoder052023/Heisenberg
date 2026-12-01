import { Link, useParams } from 'react-router-dom';
import { ActionHeading, ActionLog, ActionStatusPill, InterruptButton, useActionStream } from '../components/Actions.tsx';
import { PageHeader } from '../components/Page.tsx';
import { AgentBadge } from '../components/Status.tsx';
import { usePoll } from '../lib/api.ts';
import { ago, clock, duration } from '../lib/format.ts';
import type { ActionRecord } from '../lib/types.ts';

function ActionDetail({ id }: { id: string }) {
  const { lines, record, error } = useActionStream(id);
  return (
    <section className="min-w-0 overflow-hidden rounded-xl border border-gray-200 bg-white">
      <div className="flex items-start gap-3 border-b border-gray-100 px-5 py-3">
        <ActionHeading record={record} fallback={id} />
        {record?.status === 'running' && record.interruptible && <InterruptButton id={id} />}
      </div>
      {error && <div className="border-b border-red-100 bg-red-50 px-5 py-2 text-sm text-red-700">{error}</div>}
      <ActionLog lines={lines} className="max-h-[70vh] min-h-[240px]" />
    </section>
  );
}

function ListSkeleton() {
  return (
    <ul className="divide-y divide-gray-50">
      {Array.from({ length: 5 }, (_, i) => (
        <li key={i} className="space-y-2 px-5 py-3.5">
          <div className="skeleton h-3.5 w-3/4" />
          <div className="skeleton h-3 w-1/3" />
        </li>
      ))}
    </ul>
  );
}

export function ActivityPage() {
  const { id } = useParams();
  const { data, error } = usePoll<ActionRecord[]>('/actions', 5000);
  return (
    <>
      <PageHeader title="Activity" subtitle="Everything started from this dashboard or by an agent through the MCP server, with its full output." />
      <div className="grid gap-6 lg:grid-cols-[360px_1fr]">
        <section className="self-start overflow-hidden rounded-xl border border-gray-200 bg-white">
          {!data && !error && <ListSkeleton />}
          {!data && error && <p className="px-5 py-4 text-sm text-red-600">{error}</p>}
          {data?.length === 0 && <p className="px-5 py-4 text-sm text-gray-500">Nothing yet.</p>}
          <ul className="max-h-[75vh] divide-y divide-gray-50 overflow-auto">
            {data?.map((a) => (
              <li key={a.id}>
                <Link to={`/activity/${a.id}`} aria-current={a.id === id ? 'page' : undefined} className={`block px-5 py-3 hover:bg-gray-50 ${a.id === id ? 'bg-gray-50' : ''}`}>
                  <div className="flex items-center gap-2">
                    <span className="min-w-0 flex-1 truncate text-sm font-medium">{a.label}</span>
                    {a.origin === 'mcp' && <AgentBadge />}
                    <ActionStatusPill status={a.status} />
                  </div>
                  <div className="tabular mt-0.5 text-xs text-gray-500" title={clock(a.startedAt)}>
                    {ago(a.startedAt)} · {duration(a.startedAt, a.endedAt)}
                  </div>
                </Link>
              </li>
            ))}
          </ul>
        </section>
        {id ? <ActionDetail key={id} id={id} /> : <p className="py-10 text-center text-sm text-gray-500">Pick an action to see its output.</p>}
      </div>
    </>
  );
}
