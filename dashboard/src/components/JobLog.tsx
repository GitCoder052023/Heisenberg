import { ChevronDown, ChevronRight, FlaskConical, ShieldAlert, TriangleAlert } from 'lucide-react';
import { useEffect, useMemo, useRef, useState } from 'react';
import { usePoll } from '../lib/api.ts';
import { Ansi } from '../lib/ansi.tsx';
import type { Failure, JobLog as JobLogData } from '../lib/types.ts';

interface Block {
  title: string | null;
  start: number;
  lines: { n: number; text: string }[];
}

/** GitHub folds setup into ##[group]...##[endgroup]; keep it folded so the test output stands out. */
function toBlocks(lines: string[]): Block[] {
  const blocks: Block[] = [];
  let cur: Block = { title: null, start: 0, lines: [] };
  lines.forEach((text, n) => {
    const g = /^##\[group\](.*)$/.exec(text);
    if (g) {
      if (cur.lines.length || cur.title) blocks.push(cur);
      cur = { title: g[1], start: n, lines: [] };
      return;
    }
    if (text.startsWith('##[endgroup]')) {
      blocks.push(cur);
      cur = { title: null, start: n + 1, lines: [] };
      return;
    }
    cur.lines.push({ n, text });
  });
  if (cur.lines.length || cur.title) blocks.push(cur);
  return blocks;
}

const KIND_ICON = {
  test: FlaskConical,
  typecheck: TriangleAlert,
  lint: TriangleAlert,
  guard: ShieldAlert,
  error: TriangleAlert,
};

export function FailureList({ failures, onJump }: { failures: Failure[]; onJump?: (line: number) => void }) {
  if (!failures.length) return null;
  return (
    <ul className="divide-y divide-red-100 overflow-hidden rounded-lg border border-red-200 bg-red-50/60">
      {failures.map((f, i) => {
        const Icon = KIND_ICON[f.kind] ?? TriangleAlert;
        return (
          <li key={i} className="px-4 py-2.5">
            <button type="button" className="flex w-full items-start gap-2.5 text-left disabled:cursor-default" onClick={() => onJump?.(f.line)} disabled={!onJump}>
              <Icon className="mt-0.5 size-4 shrink-0 text-red-600" />
              <span className="min-w-0 flex-1">
                <span className="block text-sm font-medium text-red-900">{f.title}</span>
                {f.location && <span className="mono block truncate text-xs text-red-700/80">{f.location}</span>}
                {f.detail.length > 0 && <span className="mono mt-1 block whitespace-pre-wrap break-all text-xs text-red-800/90">{f.detail.slice(0, 4).join('\n')}</span>}
              </span>
              {onJump && <span className="tabular shrink-0 text-xs text-red-600 underline-offset-2 hover:underline">line {f.line + 1}</span>}
            </button>
          </li>
        );
      })}
    </ul>
  );
}

const LIMIT = 4000;

export function JobLog({ jobId, live }: { jobId: number; live: boolean }) {
  const { data, error, loading } = usePoll<JobLogData>(`/jobs/${jobId}/log`, live ? 3000 : 0);
  const [open, setOpen] = useState<Set<number>>(new Set());
  const [showAll, setShowAll] = useState(false);
  const [target, setTarget] = useState<number | null>(null);
  const scroller = useRef<HTMLDivElement>(null);

  const blocks = useMemo(() => toBlocks(data?.lines ?? []), [data]);
  const failingLines = useMemo(() => new Set((data?.failures ?? []).map((f) => f.line)), [data]);

  // A group that contains a failure starts open.
  useEffect(() => {
    if (!data) return;
    setOpen((prev) => {
      const next = new Set(prev);
      for (const b of blocks) if (b.title && b.lines.some((l) => failingLines.has(l.n) || l.text.startsWith('##[error]'))) next.add(b.start);
      return next.size === prev.size ? prev : next;
    });
  }, [data, blocks, failingLines]);

  // Follow the tail while the job is live.
  useEffect(() => {
    if (live && scroller.current && target === null) scroller.current.scrollTop = scroller.current.scrollHeight;
  }, [data, live, target]);

  useEffect(() => {
    if (target === null) return;
    const block = blocks.find((b) => b.lines.some((l) => l.n === target));
    if (block?.title && !open.has(block.start)) {
      setOpen((p) => new Set(p).add(block.start));
      return;
    }
    setShowAll(true);
    requestAnimationFrame(() => document.getElementById(`L${jobId}-${target}`)?.scrollIntoView({ block: 'center' }));
  }, [target, blocks, open, jobId]);

  if (loading && !data) {
    return (
      <div className="space-y-2 rounded-lg bg-[#0b0d10] px-4 py-4">
        {[70, 45, 85, 60].map((w, i) => (
          <div key={i} className="h-3 rounded bg-white/10" style={{ width: `${w}%` }} />
        ))}
      </div>
    );
  }
  if (error && !data) return <div className="px-1 py-4 text-sm text-red-600">{error}</div>;
  if (!data || data.source === 'none') {
    return (
      <div className="px-1 py-4 text-sm text-gray-500">
        {live
          ? "No log yet: GitHub serves it only when the job completes, and no runner on this Mac has written this job's live log (it may not have picked the job up)."
          : 'No log available from GitHub or the runners.'}
      </div>
    );
  }

  const total = blocks.reduce((n, b) => n + (b.title && !open.has(b.start) ? 1 : b.lines.length + (b.title ? 1 : 0)), 0);
  let budget = showAll ? Infinity : LIMIT;
  const visible: Block[] = [];
  for (let i = blocks.length - 1; i >= 0 && budget > 0; i--) {
    const b = blocks[i];
    const size = b.title && !open.has(b.start) ? 1 : b.lines.length + 1;
    if (size > budget && !b.title) {
      visible.unshift({ ...b, lines: b.lines.slice(-budget) });
      budget = 0;
      break;
    }
    visible.unshift(b);
    budget -= size;
  }

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-center gap-2 text-xs text-gray-500">
        <span className={`rounded-full px-2 py-0.5 ${data.source === 'runner' ? 'bg-amber-100 text-amber-800' : 'bg-gray-100 text-gray-700'}`}>
          {data.source === 'runner' ? "live from the runner's diagnostics (GitHub has no log until the job completes)" : 'from GitHub'}
        </span>
        <span className="tabular">{data.lines.length.toLocaleString()} lines</span>
        {data.live && <span className="pulse text-amber-700">live</span>}
        {data.truncated && <span>(earliest lines dropped)</span>}
      </div>
      <FailureList failures={data.failures} onJump={setTarget} />
      <div ref={scroller} className="log max-h-[560px] overflow-auto rounded-lg bg-[#0b0d10] py-2 text-[#d6dae0]">
        {!showAll && total > LIMIT && (
          <button type="button" className="mx-4 my-1 text-xs text-sky-400 hover:underline" onClick={() => setShowAll(true)}>
            Showing the last {LIMIT.toLocaleString()} lines — show all {total.toLocaleString()}
          </button>
        )}
        {visible.map((b) => {
          const isOpen = !b.title || open.has(b.start);
          return (
            <div key={b.start}>
              {b.title && (
                <button
                  type="button"
                  aria-expanded={isOpen}
                  className="flex w-full items-center gap-1 px-2 text-left text-gray-400 hover:bg-white/5"
                  onClick={() =>
                    setOpen((p) => {
                      const n = new Set(p);
                      if (n.has(b.start)) n.delete(b.start);
                      else n.add(b.start);
                      return n;
                    })
                  }
                >
                  {isOpen ? <ChevronDown className="size-3.5" /> : <ChevronRight className="size-3.5" />}
                  <span className="truncate">{b.title}</span>
                </button>
              )}
              {isOpen &&
                b.lines.map((l) => {
                  const err = l.text.startsWith('##[error]');
                  const warn = l.text.startsWith('##[warning]');
                  const hit = failingLines.has(l.n) || l.n === target;
                  return (
                    <div
                      key={l.n}
                      id={`L${jobId}-${l.n}`}
                      className={`flex gap-3 whitespace-pre-wrap break-all px-2 ${hit ? 'bg-red-500/20' : err ? 'bg-red-500/10 text-red-300' : warn ? 'text-amber-300' : ''} ${b.title ? 'pl-7' : ''}`}
                    >
                      <span className="tabular w-12 shrink-0 select-none text-right text-gray-600">{l.n + 1}</span>
                      <span className="min-w-0">
                        <Ansi text={l.text.replace(/^##\[(error|warning|debug|notice)\]/, '')} />
                      </span>
                    </div>
                  );
                })}
            </div>
          );
        })}
      </div>
    </div>
  );
}
