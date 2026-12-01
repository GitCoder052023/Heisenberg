import fs from 'node:fs';
import path from 'node:path';
import { run } from './exec.ts';
import type { Settings } from './hb.ts';

/**
 * The runners' own diagnostics. GitHub will not serve a job's log until the
 * whole run completes, but a runner writes it as it goes under _diag/pages
 * (and _diag/blocks), and its Worker log says which job that is and whether it
 * has finished. Only hb's own runners (hb runners) are read.
 */

export interface RunnerLocation {
  kind: 'linux' | 'macos';
  /** As registered on GitHub. */
  githubName: string;
  /** The container a Linux runner lives in; null for the native macOS runner. */
  container: string | null;
  diagDir: string;
}

export function runnerLocations(s: Settings): RunnerLocation[] {
  const out: RunnerLocation[] = [];
  const count = Number.isInteger(s.runners.count) && s.runners.count > 0 ? s.runners.count : 0;
  for (let i = 1; i <= count; i++) {
    out.push({ kind: 'linux', githubName: `${s.runners.name}-${i}`, container: `${s.runners.containerPrefix}-${i}`, diagDir: '/home/runner/actions-runner/_diag' });
  }
  if (s.runners.macosEnabled) {
    out.push({ kind: 'macos', githubName: `${s.runners.name}-native`, container: null, diagDir: path.join(s.runners.macosDir, '_diag') });
  }
  return out;
}

// One shell script for both kinds, so a container and the Mac are read the
// same way. Arguments arrive positionally ($1, $2), never interpolated.
const WORKER_SUMMARY = `
cd "$1" 2>/dev/null || exit 3
for w in $(ls -t Worker_*.log 2>/dev/null | head -1); do
  echo "@file $w"
  grep -m1 -F '"jobDisplayName":' "$w"
  grep -m1 -E 'JobRunner\\] Job ID ' "$w"
  grep -m1 -E 'Job result after all job steps finish' "$w"
  grep -m1 -F 'Worker] Job completed.' "$w"
done
`;

const JOB_LOG = `
cd "$1" 2>/dev/null || exit 3
id=""
for w in $(ls -t Worker_*.log 2>/dev/null | head -12); do
  if grep -q -F "\\"jobDisplayName\\": \\"$2\\"" "$w"; then
    id=$(grep -m1 -E 'JobRunner\\] Job ID ' "$w" | sed 's/.*Job ID //')
    break
  fi
done
[ -n "$id" ] || exit 4
found=0
for f in $(ls pages 2>/dev/null | grep "_\${id}_" | sort -t_ -k3 -n); do cat "pages/$f"; found=1; done
if [ "$found" = 0 ]; then
  for f in $(ls blocks 2>/dev/null | grep "_\${id}" | sort -t. -k2 -n); do cat "blocks/$f"; found=1; done
fi
[ "$found" = 1 ] || exit 5
`;

function sh(s: Settings, r: RunnerLocation, script: string, args: string[]) {
  const opts = { timeoutMs: 15_000, maxBuffer: 64 * 1024 * 1024 };
  if (r.container) return run(s.docker, ['exec', r.container, 'sh', '-c', script, 'sh', r.diagDir, ...args], opts);
  return run('/bin/sh', ['-c', script, 'sh', r.diagDir, ...args], opts);
}

export interface WorkerSummary {
  file: string | null;
  startedAt: string | null;
  jobName: string | null;
  jobId: string | null;
  result: string | null;
  finished: boolean;
}

export function parseWorkerSummary(out: string): WorkerSummary {
  const summary: WorkerSummary = { file: null, startedAt: null, jobName: null, jobId: null, result: null, finished: false };
  for (const line of out.split('\n')) {
    let m: RegExpExecArray | null;
    if ((m = /^@file (Worker_(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})-utc\.log)$/.exec(line))) {
      summary.file = m[1];
      summary.startedAt = `${m[2]}-${m[3]}-${m[4]}T${m[5]}:${m[6]}:${m[7]}Z`;
    } else if ((m = /"jobDisplayName":\s*"(.*)"/.exec(line))) summary.jobName = m[1];
    else if ((m = /Job ID ([0-9a-f-]+)/.exec(line))) summary.jobId = m[1];
    else if ((m = /Job result after all job steps finish: (\w+)/.exec(line))) summary.result = m[1];
    else if (/Worker\] Job completed\./.test(line)) summary.finished = true;
  }
  return summary;
}

export async function workerSummary(s: Settings, r: RunnerLocation): Promise<WorkerSummary | null> {
  if (!r.container && !fs.existsSync(r.diagDir)) return null;
  const res = await sh(s, r, WORKER_SUMMARY, []);
  if (!res.ok && !res.stdout) return null;
  return parseWorkerSummary(res.stdout);
}

/** The live log of the job of this name on this runner, or null if the runner no longer has it. */
export async function liveJobLog(s: Settings, r: RunnerLocation, jobName: string): Promise<string | null> {
  const res = await sh(s, r, JOB_LOG, [jobName]);
  return res.ok ? res.stdout : null;
}
