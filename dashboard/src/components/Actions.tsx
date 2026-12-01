import { Square, Terminal, X } from 'lucide-react';
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { Link } from 'react-router-dom';
import { api, errorText } from '../lib/api.ts';
import { Ansi, stripAnsi } from '../lib/ansi.tsx';
import { short } from '../lib/format.ts';
import type { ActionDetail, ActionLine, ActionParams, ActionRecord, ActionType } from '../lib/types.ts';
import { AgentBadge } from './Status.tsx';
import { Button, Check, Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle, ErrorNote, Input } from './ui.tsx';

/**
 * Every button that changes something goes through here: a confirm step sized
 * to the damage it can do, then the action's output streamed live in a console
 * that stays open across pages.
 */
export interface ActionRequest {
  type: ActionType;
  params?: ActionParams;
  title: string;
  body?: ReactNode;
  /** "type" makes the operator type `phrase` before the button arms. */
  confirm: 'none' | 'confirm' | 'type';
  phrase?: string;
  danger?: boolean;
  cta: string;
  /** Boolean flags the operator can set in the dialog, merged into params. */
  options?: { key: 'force' | 'local'; label: ReactNode }[];
}

interface Ctx {
  request: (r: ActionRequest) => void;
  /** For dialogs that do their own confirming (deploy a commit, roll back). */
  start: (type: ActionType, params?: ActionParams) => Promise<void>;
  open: (id: string) => void;
  lastStarted: ActionRecord | null;
}

const ActionsContext = createContext<Ctx | null>(null);

export function useActions(): Ctx {
  const ctx = useContext(ActionsContext);
  if (!ctx) throw new Error('useActions outside ActionsProvider');
  return ctx;
}

export function ActionsProvider({ children }: { children: ReactNode }) {
  const [pending, setPending] = useState<ActionRequest | null>(null);
  const [consoleId, setConsoleId] = useState<string | null>(null);
  const [lastStarted, setLastStarted] = useState<ActionRecord | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const startAction = useCallback(async (type: ActionType, params?: ActionParams) => {
    const rec = await api<ActionRecord>('/actions', { method: 'POST', body: { type, params: params ?? {} } });
    setLastStarted(rec);
    setConsoleId(rec.id);
  }, []);

  const request = useCallback(
    (r: ActionRequest) => {
      if (r.confirm === 'none') startAction(r.type, r.params).catch((err) => setNotice(errorText(err)));
      else setPending(r);
    },
    [startAction]
  );

  const value = useMemo(() => ({ request, start: startAction, open: setConsoleId, lastStarted }), [request, startAction, lastStarted]);

  return (
    <ActionsContext.Provider value={value}>
      {children}
      {pending && <ConfirmDialog req={pending} onClose={() => setPending(null)} onConfirm={startAction} />}
      {consoleId && <ActionConsole id={consoleId} onClose={() => setConsoleId(null)} />}
      {notice && (
        <div role="alert" className="fixed bottom-5 right-5 z-[60] flex max-w-md items-start gap-3 rounded-lg border border-red-200 bg-white px-4 py-3 text-sm text-red-700 shadow-lg">
          <span className="min-w-0 flex-1">{notice}</span>
          <button type="button" aria-label="Dismiss" className="text-gray-400 hover:text-gray-700" onClick={() => setNotice(null)}>
            <X className="size-4" />
          </button>
        </div>
      )}
    </ActionsContext.Provider>
  );
}

function ConfirmDialog({ req, onClose, onConfirm }: { req: ActionRequest; onClose: () => void; onConfirm: (type: ActionType, params?: ActionParams) => Promise<void> }) {
  const [typed, setTyped] = useState('');
  const [flags, setFlags] = useState<Record<string, boolean>>({});
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const armed = req.confirm !== 'type' || typed.trim() === req.phrase;

  const go = async () => {
    setBusy(true);
    setError(null);
    try {
      const params: ActionParams = { ...req.params };
      for (const o of req.options ?? []) if (flags[o.key]) params[o.key] = true;
      await onConfirm(req.type, params);
      onClose();
    } catch (err) {
      setError(errorText(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(o) => !o && !busy && onClose()}>
      <DialogContent className="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>{req.title}</DialogTitle>
          <DialogDescription>{req.body}</DialogDescription>
        </DialogHeader>
        {req.options && req.options.length > 0 && (
          <div className="grid gap-2.5">
            {req.options.map((o) => (
              <Check key={o.key} checked={!!flags[o.key]} onChange={(v) => setFlags((f) => ({ ...f, [o.key]: v }))}>
                {o.label}
              </Check>
            ))}
          </div>
        )}
        {req.confirm === 'type' && (
          <label className="grid gap-1.5 text-sm">
            <span className="text-gray-600">
              Type <code className="mono rounded bg-gray-100 px-1.5 py-0.5 text-gray-900">{req.phrase}</code> to confirm
            </span>
            <Input
              autoFocus
              autoComplete="off"
              spellCheck={false}
              value={typed}
              onChange={(e) => setTyped(e.target.value)}
              className="mono"
              onKeyDown={(e) => e.key === 'Enter' && armed && !busy && void go()}
            />
          </label>
        )}
        {error && <ErrorNote>{error}</ErrorNote>}
        <DialogFooter>
          <Button variant="outline" size="sm" onClick={onClose} disabled={busy}>
            Cancel
          </Button>
          <Button variant={req.danger ? 'destructive' : 'dark'} size="sm" disabled={!armed || busy} onClick={() => void go()} data-autofocus={req.confirm !== 'type' ? '' : undefined}>
            {busy ? 'Starting…' : req.cta}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

const STATUS_STYLE: Record<ActionRecord['status'], string> = {
  running: 'bg-amber-100 text-amber-800',
  succeeded: 'bg-emerald-100 text-emerald-800',
  failed: 'bg-red-100 text-red-800',
  interrupted: 'bg-orange-100 text-orange-800',
  lost: 'bg-gray-200 text-gray-700',
};

export function ActionStatusPill({ status }: { status: ActionRecord['status'] }) {
  return <span className={`rounded-full px-2 py-0.5 text-xs font-medium ${STATUS_STYLE[status] ?? STATUS_STYLE.lost}`}>{status}</span>;
}

/**
 * An action's output: what is already on disk, then the rest live over SSE
 * until the action ends. The stream replays from the start, so the snapshot
 * only fills the screen until the stream's first batch arrives.
 */
export function useActionStream(id: string) {
  const [lines, setLines] = useState<ActionLine[]>([]);
  const [record, setRecord] = useState<ActionRecord | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let streamed = false;
    let closed = false;
    setLines([]);
    setRecord(null);
    setError(null);
    api<ActionDetail>(`/actions/${encodeURIComponent(id)}`).then(
      (d) => {
        if (closed) return;
        setRecord((r) => r ?? d.action);
        if (!streamed) setLines(d.lines ?? []);
      },
      (err) => !closed && setError(errorText(err))
    );
    const es = new EventSource(`/api/actions/${encodeURIComponent(id)}/stream`);
    es.addEventListener('lines', (e) => {
      const batch = JSON.parse((e as MessageEvent<string>).data) as ActionLine[];
      setLines((prev) => {
        if (streamed) return prev.concat(batch);
        streamed = true;
        return batch;
      });
    });
    es.addEventListener('end', (e) => {
      setRecord(JSON.parse((e as MessageEvent<string>).data) as ActionRecord);
      es.close();
    });
    return () => {
      closed = true;
      es.close();
    };
  }, [id]);

  return { lines, record, error };
}

export function ActionLog({ lines, follow = true, className = '' }: { lines: ActionLine[]; follow?: boolean; className?: string }) {
  const ref = useRef<HTMLDivElement>(null);
  const stick = useRef(true);
  useEffect(() => {
    const el = ref.current;
    if (el && follow && stick.current) el.scrollTop = el.scrollHeight;
  }, [lines, follow]);
  return (
    <div
      ref={ref}
      onScroll={(e) => {
        const el = e.currentTarget;
        stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
      }}
      className={`log overflow-auto bg-[#0b0d10] px-4 py-3 text-[#d6dae0] ${className}`}
    >
      {lines.length === 0 && <div className="text-gray-500">waiting for output…</div>}
      {lines.map((l, i) => {
        const plain = stripAnsi(l.text);
        return (
          <div
            key={i}
            className={`flex gap-3 whitespace-pre-wrap break-all ${plain.startsWith('==>') ? 'mt-2 text-white' : ''} ${/^\s*(error|fatal)\b|\x1b\[(1;)?31m/i.test(l.text) ? 'bg-red-500/10' : ''}`}
          >
            <span className="tabular shrink-0 select-none text-gray-600">{new Date(l.t).toLocaleTimeString(undefined, { hour12: false })}</span>
            <span className="min-w-0">
              <Ansi text={l.text} />
            </span>
          </div>
        );
      })}
    </div>
  );
}

/** Sends SIGINT; asks once more in place rather than in a second dialog. */
export function InterruptButton({ id }: { id: string }) {
  const [armed, setArmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!armed) return;
    const t = window.setTimeout(() => setArmed(false), 5000);
    return () => window.clearTimeout(t);
  }, [armed]);

  const send = async () => {
    setBusy(true);
    setError(null);
    try {
      await api(`/actions/${encodeURIComponent(id)}/interrupt`, { method: 'POST', body: {} });
      setArmed(false);
    } catch (err) {
      setError(errorText(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <span className="inline-flex items-center gap-2">
      {error && <span className="text-xs text-red-600">{error}</span>}
      {armed ? (
        <Button size="sm" variant="destructive" onClick={() => void send()} disabled={busy}>
          <Square /> {busy ? 'Sending…' : 'Send Ctrl-C'}
        </Button>
      ) : (
        <Button size="sm" variant="outline" onClick={() => setArmed(true)} title="Send Ctrl-C (SIGINT) to this action">
          <Square /> Interrupt
        </Button>
      )}
    </span>
  );
}

export function ActionHeading({ record, fallback }: { record: ActionRecord | null; fallback: string }) {
  return (
    <div className="min-w-0 flex-1">
      <div className="flex flex-wrap items-center gap-2">
        <h2 className="truncate text-base font-semibold">{record?.label ?? fallback}</h2>
        {record && <ActionStatusPill status={record.status} />}
        {record?.origin === 'mcp' && <AgentBadge />}
        {record?.exitCode != null && <span className="text-xs text-gray-500">exit {record.exitCode}</span>}
        {record?.sha && (
          <Link to={`/deployments/${record.sha}`} className="mono text-xs text-gray-500 hover:text-gray-900 hover:underline">
            {short(record.sha)} →
          </Link>
        )}
      </div>
      {record && record.commands.length > 0 && (
        <div className="mono mt-1 space-y-0.5 text-xs text-gray-500">
          {record.commands.map((c, i) => (
            <div key={i} className="truncate" title={c}>
              $ {c}
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

function ActionConsole({ id, onClose }: { id: string; onClose: () => void }) {
  const { lines, record, error } = useActionStream(id);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === 'Escape' && !document.querySelector('[role=dialog]') && onClose();
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, [onClose]);

  return (
    <aside aria-label="Action output" className="fixed inset-y-0 right-0 z-40 flex w-full max-w-[860px] flex-col border-l border-gray-200 bg-white shadow-2xl">
      <header className="flex items-start gap-3 border-b border-gray-200 px-5 py-4">
        <Terminal className="mt-0.5 size-5 shrink-0 text-gray-500" />
        <ActionHeading record={record} fallback="Action" />
        {record?.status === 'running' && record.interruptible && <InterruptButton id={id} />}
        <Button size="icon-sm" variant="ghost" onClick={onClose} aria-label="Close output">
          <X />
        </Button>
      </header>
      {error && <div className="border-b border-red-100 bg-red-50 px-5 py-2 text-sm text-red-700">{error}</div>}
      <ActionLog lines={lines} className="flex-1" />
      <footer className="border-t border-gray-200 px-5 py-2 text-xs text-gray-500">
        Runs detached from the dashboard: closing this panel or stopping hb dash does not stop it. Full output:{' '}
        <Link to={`/activity/${id}`} className="underline-offset-2 hover:underline" onClick={onClose}>
          Activity
        </Link>
        .
      </footer>
    </aside>
  );
}
