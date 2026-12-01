import { AlertTriangle, Hexagon, Loader2, LogOut } from 'lucide-react';
import { createContext, useContext, useEffect } from 'react';
import { NavLink, Outlet, useNavigate } from 'react-router-dom';
import { api, usePoll } from '../lib/api.ts';
import { short } from '../lib/format.ts';
import type { Overview } from '../lib/types.ts';
import { useActions } from './Actions.tsx';
import { AgentBadge, ColorTag } from './Status.tsx';

const NAV = [
  { to: '/', label: 'Deployments', end: true },
  { to: '/production', label: 'Production' },
  { to: '/runners', label: 'CI runners' },
  { to: '/activity', label: 'Activity' },
];

const OverviewContext = createContext<Overview | null>(null);

/** The header's poll, shared so a page can ask whether GitHub is configured without polling again. */
export function useOverview(): Overview | null {
  return useContext(OverviewContext);
}

export function Layout() {
  const { data, error } = usePoll<Overview>('/overview', 4000);
  const { open } = useActions();
  const navigate = useNavigate();
  const p = data?.production;

  useEffect(() => {
    document.title = data?.app ? `hb · ${data.app}` : 'hb';
  }, [data?.app]);

  return (
    <OverviewContext.Provider value={data}>
      <div className="min-h-screen">
        <header className="sticky top-0 z-30 border-b border-gray-200 bg-white/90 backdrop-blur">
          <div className="mx-auto flex max-w-[1240px] flex-wrap items-center gap-x-4 gap-y-2 px-6 pt-4">
            <div className="flex min-w-0 items-center gap-2">
              <span className="flex size-7 shrink-0 items-center justify-center rounded-md bg-gray-900 text-white">
                <Hexagon className="size-4" strokeWidth={2.4} />
              </span>
              <span className="font-semibold tracking-tight">Heisenberg</span>
              <span className="text-gray-300">/</span>
              {data ? <span className="truncate text-gray-700">{data.app}</span> : <span className="skeleton h-4 w-24" />}
              {data?.domain && <span className="hidden truncate text-xs text-gray-400 sm:inline">{data.domain}</span>}
            </div>
            <div className="ml-auto flex flex-wrap items-center justify-end gap-2 text-xs">
              {p?.currentTag && (
                <span className="inline-flex items-center gap-2 rounded-full border border-gray-200 bg-white px-3 py-1">
                  <span className={`size-2 rounded-full ${p.offline ? 'bg-gray-400' : 'bg-emerald-500'}`} />
                  Live <span className="mono font-medium">{short(p.currentTag)}</span>
                  <ColorTag color={p.activeColor} />
                </span>
              )}
              {p?.offline && <span className="rounded-full bg-red-100 px-3 py-1 font-medium text-red-800">Offline (planned)</span>}
              {p?.autodeployPaused && (
                <span className="rounded-full bg-amber-100 px-3 py-1 font-medium text-amber-800" title={p.autodeployPaused}>
                  Auto-deploy paused
                </span>
              )}
              {p?.deployLock && <span className="rounded-full bg-amber-100 px-3 py-1 font-medium text-amber-800">Deploy lock held</span>}
              <button
                type="button"
                title="Sign out"
                aria-label="Sign out"
                className="rounded-full p-1.5 text-gray-400 hover:bg-gray-100 hover:text-gray-700"
                onClick={() => api('/session', { method: 'DELETE', body: {} }).finally(() => navigate('/login', { replace: true }))}
              >
                <LogOut className="size-4" />
              </button>
            </div>
          </div>
          <nav className="mx-auto flex max-w-[1240px] gap-1 overflow-x-auto px-4">
            {NAV.map((n) => (
              <NavLink
                key={n.to}
                to={n.to}
                end={n.end}
                className={({ isActive }) =>
                  `whitespace-nowrap border-b-2 px-3 py-3 text-sm ${isActive ? 'border-gray-900 font-medium text-gray-900' : 'border-transparent text-gray-500 hover:text-gray-900'}`
                }
              >
                {n.label}
              </NavLink>
            ))}
          </nav>
        </header>

        {(error || (data?.alerts.length ?? 0) > 0) && (
          <div className="border-b border-amber-200 bg-amber-50">
            <ul className="mx-auto max-w-[1240px] space-y-1 px-6 py-2.5 text-sm text-amber-900">
              {error && (
                <li className="flex gap-2">
                  <AlertTriangle className="mt-0.5 size-4 shrink-0" /> hb dash: {error}
                </li>
              )}
              {data?.alerts.map((a) => (
                <li key={a} className="flex gap-2">
                  <AlertTriangle className="mt-0.5 size-4 shrink-0" /> {a}
                </li>
              ))}
            </ul>
          </div>
        )}

        <main className="mx-auto max-w-[1240px] px-6 py-8 pb-24">
          <Outlet />
        </main>

        {data && data.running.length > 0 && (
          <div className="fixed bottom-5 left-1/2 z-30 flex max-w-[calc(100%-2rem)] -translate-x-1/2 flex-wrap justify-center gap-2">
            {data.running.map((r) => (
              <button
                key={r.id}
                type="button"
                onClick={() => open(r.id)}
                className="flex items-center gap-2 rounded-full bg-gray-900 px-4 py-2 text-sm text-white shadow-lg hover:bg-gray-800"
              >
                <Loader2 className="size-4 animate-spin" /> {r.label}
                {r.origin === 'mcp' && <AgentBadge />}
                <span className="text-gray-400">— show output</span>
              </button>
            ))}
          </div>
        )}
      </div>
    </OverviewContext.Provider>
  );
}
