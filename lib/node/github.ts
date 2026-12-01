import { run, TtlCache } from './exec.ts';

/**
 * GitHub, with this Mac's `gh` login -- the identity hb's CI gate, incident
 * reports and runners already use. The token is borrowed from `gh auth token`
 * at run time and held in memory only. Reads go straight to the REST API (a
 * `gh api` process costs seconds; a request well under one). Anything that
 * CHANGES GitHub (re-run, cancel) runs through the gh CLI as an action, so it
 * is logged like every other action.
 */
export class GitHub {
  readonly repo: string;
  private cache = new TtlCache();
  private token: Promise<string> | null = null;

  constructor(repo: string) {
    this.repo = repo;
  }

  get enabled(): boolean {
    return /^[\w.-]+\/[\w.-]+$/.test(this.repo);
  }

  private auth(): Promise<string> {
    if (!this.token) {
      this.token = run('gh', ['auth', 'token'], { timeoutMs: 10_000 }).then((res) => {
        const t = res.stdout.trim();
        if (!res.ok || !t) {
          this.token = null;
          throw new GitHubError('auth', 'gh is not signed in on this Mac (gh auth login)');
        }
        return t;
      });
    }
    return this.token;
  }

  private async request(path: string, init: { method?: string; body?: string } = {}): Promise<Response> {
    if (!this.enabled) throw new GitHubError(path, 'no GitHub repository is configured (source.githubRepo)');
    const url = path.startsWith('https://') ? path : `https://api.github.com/${path}`;
    const res = await fetch(url, {
      method: init.method ?? 'GET',
      body: init.body,
      headers: {
        Authorization: `Bearer ${await this.auth()}`,
        Accept: 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'heisenberg-hb',
      },
      signal: AbortSignal.timeout(60_000),
    });
    if (res.status === 401) this.token = null;
    return res;
  }

  api<T>(path: string, ttlMs = 10_000): Promise<T> {
    return this.cache.get(`api:${path}`, ttlMs, async () => {
      const res = await this.request(path);
      if (!res.ok) throw new GitHubError(path, `${res.status} ${(await res.text()).slice(0, 200)}`);
      return (await res.json()) as T;
    });
  }

  graphql<T>(query: string, variables: Record<string, unknown>, ttlMs: number): Promise<T> {
    return this.cache.get(`gql:${query}:${JSON.stringify(variables)}`, ttlMs, async () => {
      const res = await this.request('graphql', { method: 'POST', body: JSON.stringify({ query, variables }) });
      const body = (await res.json()) as { data?: T; errors?: { message: string }[] };
      if (!res.ok || body.errors?.length || !body.data) {
        throw new GitHubError('graphql', body.errors?.map((e) => e.message).join('; ') || `${res.status}`);
      }
      return body.data;
    });
  }

  /** Raw text (job logs). Null when GitHub has none yet: logs 404 until the run completes. */
  text(path: string, ttlMs: number): Promise<string | null> {
    return this.cache.get(`text:${path}`, ttlMs, async () => {
      const res = await this.request(path);
      if (res.status === 404 || res.status === 410) return null;
      if (!res.ok) throw new GitHubError(path, `${res.status}`);
      return res.text();
    });
  }

  pin(path: string, ttlMs: number, kind: 'api' | 'text' = 'api'): void {
    this.cache.extend(`${kind}:${path}`, ttlMs);
  }

  invalidate(): void {
    this.cache.clear('api:');
    this.cache.clear('gql:');
  }

  r(path: string): string {
    return `repos/${this.repo}/${path}`;
  }

  get owner(): string {
    return this.repo.split('/')[0];
  }

  get name(): string {
    return this.repo.split('/')[1];
  }
}

export class GitHubError extends Error {
  readonly path: string;

  constructor(path: string, detail: string) {
    super(`GitHub ${path}: ${detail}`);
    this.path = path;
  }
}

// --- The slices of the REST payloads read here ----------------------------------

export interface GhRun {
  id: number;
  name: string;
  path: string;
  head_branch: string;
  head_sha: string;
  event: string;
  status: string;
  conclusion: string | null;
  run_attempt: number;
  created_at: string;
  updated_at: string;
  run_started_at: string;
  html_url: string;
  display_title: string;
}

export interface GhJob {
  id: number;
  run_id: number;
  run_attempt: number;
  name: string;
  status: string;
  conclusion: string | null;
  started_at: string | null;
  completed_at: string | null;
  runner_name: string | null;
  html_url: string;
  steps?: { name: string; status: string; conclusion: string | null; number: number; started_at: string | null; completed_at: string | null }[];
}

export interface GhRunner {
  id: number;
  name: string;
  status: 'online' | 'offline';
  busy: boolean;
}
