import { CheckCircle2, CircleDashed, CircleSlash, Loader2, MinusCircle, XCircle } from 'lucide-react';
import type { DeploymentStatus, StageState } from '../lib/types.ts';

/** Every status a commit on the deploy branch can be in, as a dot and a word. */
const DEPLOY: Record<DeploymentStatus, { label: string; dot: string; text: string; pulse?: boolean }> = {
  queued: { label: 'Queued', dot: 'bg-gray-400', text: 'text-gray-600' },
  ci_running: { label: 'CI running', dot: 'bg-amber-500', text: 'text-amber-700', pulse: true },
  ci_passed: { label: 'CI passed', dot: 'bg-sky-500', text: 'text-sky-700' },
  ci_failed: { label: 'CI failed', dot: 'bg-red-500', text: 'text-red-700' },
  cancelled: { label: 'Cancelled', dot: 'bg-gray-400', text: 'text-gray-500' },
  deploying: { label: 'Deploying', dot: 'bg-amber-500', text: 'text-amber-700', pulse: true },
  live: { label: 'Live', dot: 'bg-emerald-500', text: 'text-emerald-700' },
  superseded: { label: 'Ready', dot: 'bg-emerald-300', text: 'text-gray-600' },
  rolled_back: { label: 'Rolled back', dot: 'bg-orange-500', text: 'text-orange-700' },
  failed: { label: 'Failed', dot: 'bg-red-500', text: 'text-red-700' },
  not_deployed: { label: 'Not deployed', dot: 'bg-gray-300', text: 'text-gray-500' },
};

export function DeployStatus({ status, className = '' }: { status: DeploymentStatus; className?: string }) {
  const s = DEPLOY[status] ?? DEPLOY.not_deployed;
  return (
    <span className={`inline-flex items-center gap-2 text-sm font-medium ${s.text} ${className}`}>
      <span className={`size-2.5 shrink-0 rounded-full ${s.dot} ${s.pulse ? 'pulse' : ''}`} aria-hidden />
      {s.label}
    </span>
  );
}

export type IconState = StageState | 'cancelled';

/** A GitHub job/step status and conclusion, or a deploy stage's state, as one icon. */
export function StateIcon({ state, className = 'size-4' }: { state: IconState; className?: string }) {
  switch (state) {
    case 'done':
      return <CheckCircle2 className={`${className} text-emerald-600`} aria-label="passed" />;
    case 'failed':
      return <XCircle className={`${className} text-red-600`} aria-label="failed" />;
    case 'running':
      return <Loader2 className={`${className} animate-spin text-amber-600`} aria-label="running" />;
    case 'skipped':
      return <MinusCircle className={`${className} text-gray-300`} aria-label="skipped" />;
    case 'cancelled':
      return <CircleSlash className={`${className} text-gray-400`} aria-label="cancelled" />;
    default:
      return <CircleDashed className={`${className} text-gray-300`} aria-label="not reached" />;
  }
}

export function ghState(status: string, conclusion: string | null): IconState {
  if (status !== 'completed') return status === 'in_progress' ? 'running' : 'pending';
  if (conclusion === 'success') return 'done';
  if (conclusion === 'skipped' || conclusion === 'neutral') return 'skipped';
  if (conclusion === 'cancelled') return 'cancelled';
  return 'failed';
}

/** blue or green, the way the header and the production page show it. */
export function ColorTag({ color }: { color: 'blue' | 'green' }) {
  return (
    <span className={`inline-flex items-center gap-1.5 rounded px-1.5 py-px text-xs font-medium ${color === 'blue' ? 'bg-sky-100 text-sky-800' : 'bg-emerald-100 text-emerald-800'}`}>
      <span className={`size-1.5 rounded-full ${color === 'blue' ? 'bg-sky-500' : 'bg-emerald-500'}`} aria-hidden />
      {color}
    </span>
  );
}

/** Marks an action an AI agent started through hb's MCP server. */
export function AgentBadge() {
  return (
    <span className="rounded-full bg-violet-100 px-1.5 py-px text-[10px] font-semibold uppercase tracking-wide text-violet-800" title="Started by an agent through the MCP server">
      MCP
    </span>
  );
}
