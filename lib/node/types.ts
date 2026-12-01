/**
 * The wire format of hb's Node layer: what the dashboard's API returns and what
 * the MCP server's tools answer with. Everything is read off what hb already
 * writes (the state directory, the watcher's log, GitHub, Docker); nothing here
 * is a new rule about deploys. Statuses summarise those sources.
 */

export type DeploymentStatus =
  | 'queued'
  | 'ci_running'
  | 'ci_passed'
  | 'ci_failed'
  | 'cancelled'
  | 'deploying'
  | 'live'
  | 'superseded'
  | 'rolled_back'
  | 'failed'
  | 'not_deployed';

export interface CheckState {
  status: 'queued' | 'in_progress' | 'completed' | 'waiting' | 'pending' | 'requested';
  conclusion: string | null;
  url: string | null;
  startedAt: string | null;
  completedAt: string | null;
}

export interface DeploymentSummary {
  sha: string;
  tag: string;
  message: string;
  author: string;
  committedAt: string | null;
  status: DeploymentStatus;
  /** Plain-English reason for the status ("failed its smoke gate", "CI: failure"). */
  statusDetail: string;
  isLive: boolean;
  runId: number | null;
  runAttempt: number | null;
  runUrl: string | null;
  /** The CI check deploys are gated on (ci.check), when there is one. */
  check: CheckState | null;
  ciStartedAt: string | null;
  ciCompletedAt: string | null;
  deployStartedAt: string | null;
  deployCompletedAt: string | null;
  failedGate: string | null;
  /** Things the operator should know that do not change the status. */
  notes: string[];
}

export interface RunRef {
  id: number;
  attempt: number;
  workflow: string;
  event: string;
  branch: string;
  status: string;
  conclusion: string | null;
  createdAt: string;
  url: string;
  title: string;
}

export interface CiStep {
  number: number;
  name: string;
  status: string;
  conclusion: string | null;
  startedAt: string | null;
  completedAt: string | null;
}

export interface Failure {
  kind: 'test' | 'typecheck' | 'lint' | 'guard' | 'error';
  title: string;
  detail: string[];
  location: string | null;
  /** 0-based line in the job log, so the UI can jump to it. */
  line: number;
}

export interface CiJob {
  id: number;
  name: string;
  status: string;
  conclusion: string | null;
  startedAt: string | null;
  completedAt: string | null;
  runnerName: string | null;
  url: string;
  steps: CiStep[];
  failures: Failure[];
}

export interface JobLog {
  lines: string[];
  failures: Failure[];
  source: 'github' | 'runner' | 'none';
  live: boolean;
  truncated: boolean;
}

export type StageState = 'pending' | 'running' | 'done' | 'failed' | 'skipped';

export interface Stage {
  key: string;
  label: string;
  state: StageState;
  startedAt: string | null;
  completedAt: string | null;
  lines: string[];
}

export interface DeployRecord {
  /** The watcher's log, or an action started from the dashboard or an agent. */
  source: 'watch.log' | 'action';
  actionId: string | null;
  tag: string;
  startedAt: string | null;
  completedAt: string | null;
  outcome: 'running' | 'succeeded' | 'failed' | 'ci-pending' | 'unknown';
  error: string | null;
  stages: Stage[];
}

export interface IncidentRef {
  file: string;
  at: string;
  tag: string;
  stage: string;
  /** Filed on GitHub (or never meant to be); false while it waits in pending/. */
  sent: boolean;
}

export interface DeploymentDetail {
  summary: DeploymentSummary;
  runs: RunRef[];
  run: RunRef | null;
  jobs: CiJob[];
  deploys: DeployRecord[];
  incidents: IncidentRef[];
  imageAvailable: boolean;
}

export interface ContainerInfo {
  name: string;
  service: string;
  image: string;
  state: string;
  status: string;
}

export interface ProductionState {
  app: string;
  domain: string;
  branch: string;
  currentTag: string;
  currentSha: string;
  currentMessage: string;
  previousTag: string;
  lastGoodTag: string;
  activeColor: 'blue' | 'green';
  colorTags: { blue: string; green: string };
  deployedAt: string;
  autodeployPaused: string | null;
  offline: boolean;
  watcherLoaded: boolean;
  deployLock: boolean;
  /** Where origin/<branch> points in the production checkout. */
  branchSha: string;
  failedReleases: { tag: string; gate: string; at: string }[];
  incidents: IncidentRef[];
  pendingIncidentReports: number;
  containers: ContainerInfo[];
  images: { tag: string; created: string; size: string }[];
  health: { ready: string; public: string };
  dockerUp: boolean;
}

export interface RunnerInfo {
  kind: 'linux' | 'macos';
  name: string;
  githubStatus: 'online' | 'offline' | 'absent';
  busy: boolean;
  localState: string;
  currentJob: { name: string; startedAt: string | null; finished: boolean; result: string | null } | null;
}

export interface QueuedRun extends RunRef {
  headSha: string;
  ageMinutes: number;
  stale: boolean;
  reason: string;
}

export interface RunnersState {
  enabled: boolean;
  runners: RunnerInfo[];
  queue: QueuedRun[];
  idleSince: string | null;
  guards: { label: string; ok: boolean; detail: string }[];
  alerts: string[];
}

export type ActionType =
  | 'deploy'
  | 'rollback'
  | 'autodeploy-pause'
  | 'autodeploy-resume'
  | 'offline'
  | 'online'
  | 'runners-up'
  | 'runners-down'
  | 'runners-status'
  | 'run-rerun-failed'
  | 'run-cancel'
  | 'verify'
  | 'status'
  | 'doctor';

export interface ActionParams {
  sha?: string;
  tag?: string;
  runId?: number;
  force?: boolean;
  local?: boolean;
}

export interface ActionRecord {
  id: string;
  type: ActionType;
  label: string;
  params: ActionParams;
  commands: string[];
  status: 'running' | 'succeeded' | 'failed' | 'interrupted' | 'lost';
  exitCode: number | null;
  startedAt: string;
  endedAt: string | null;
  pid: number | null;
  interruptible: boolean;
  /** Who started it: the dashboard, or an agent through the MCP server. */
  origin: 'dashboard' | 'mcp';
  /** The commit the action concerns, when it concerns one. */
  sha: string | null;
}

export interface ActionLine {
  t: number;
  text: string;
}

export interface Overview {
  app: string;
  domain: string;
  production: Pick<ProductionState, 'currentTag' | 'activeColor' | 'autodeployPaused' | 'deployLock' | 'lastGoodTag' | 'offline'>;
  running: ActionRecord[];
  alerts: string[];
  github: boolean;
  /** owner/name on GitHub, '' when there is none. */
  githubRepo: string;
  /** The CI check deploys are gated on (ci.check), '' when there is none. */
  ciCheck: string;
  ciRequired: boolean;
  branch: string;
  imageName: string;
}
