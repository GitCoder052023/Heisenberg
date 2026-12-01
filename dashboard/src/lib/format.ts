export function ago(iso: string | null | undefined, now = Date.now()): string {
  if (!iso) return '—';
  const s = Math.round((now - Date.parse(iso)) / 1000);
  if (!Number.isFinite(s)) return '—';
  if (s < 45) return 'just now';
  if (s < 3600) return `${Math.round(s / 60)}m ago`;
  if (s < 86_400) return `${Math.round(s / 3600)}h ago`;
  return `${Math.round(s / 86_400)}d ago`;
}

export function duration(from: string | null | undefined, to: string | null | undefined, now = Date.now()): string {
  if (!from) return '—';
  const end = to ? Date.parse(to) : now;
  const s = Math.max(0, Math.round((end - Date.parse(from)) / 1000));
  if (!Number.isFinite(s)) return '—';
  if (s < 60) return `${s}s`;
  if (s < 3600) return `${Math.floor(s / 60)}m ${String(s % 60).padStart(2, '0')}s`;
  return `${Math.floor(s / 3600)}h ${String(Math.floor((s % 3600) / 60)).padStart(2, '0')}m`;
}

export function clock(iso: string | null | undefined): string {
  if (!iso) return '—';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso;
  return d.toLocaleString(undefined, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit' });
}

export const short = (sha: string | null | undefined) => (sha ?? '').slice(0, 7);

/** A commit on GitHub, or null when no repository is configured. */
export const commitUrl = (githubRepo: string | undefined, sha: string) => (githubRepo ? `https://github.com/${githubRepo}/commit/${sha}` : null);

/** What deploys are gated on: the named check (ci.check), or plain "CI" without one. */
export const gateName = (ciCheck: string | undefined) => (ciCheck ? `"${ciCheck}" check` : 'CI');

/** An image as Docker names it, when the image name is known. */
export const imageRef = (imageName: string | undefined, tag: string) => (imageName && tag ? `${imageName}:${tag}` : tag);
