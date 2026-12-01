import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ContainerInfo, IncidentRef, ProductionState } from './types.ts';
import { run, SHA, TAG, TtlCache } from './exec.ts';
import type { Settings } from './hb.ts';

/**
 * Production as hb's state directory describes it. These files are written by
 * hb deploy, hb rollback and hb watch; this module only reads them. Changing
 * any of them is done by running those commands.
 */

export function readState(stateDir: string, name: string): string {
  try {
    return fs.readFileSync(path.join(stateDir, name), 'utf8').trim();
  } catch {
    return '';
  }
}

export function failedReleases(stateDir: string): Map<string, { gate: string; at: string }> {
  const dir = path.join(stateDir, 'failed-releases');
  const out = new Map<string, { gate: string; at: string }>();
  let names: string[] = [];
  try {
    names = fs.readdirSync(dir);
  } catch {
    return out;
  }
  for (const tag of names) {
    if (!SHA.test(tag)) continue;
    const file = path.join(dir, tag);
    out.set(tag, { gate: fs.readFileSync(file, 'utf8').trim(), at: fs.statSync(file).mtime.toISOString() });
  }
  return out;
}

// lib/incident.sh: <UTC stamp>-<stage>-<tag>.md, a copy in pending/ until GitHub has it.
const INCIDENT_FILE = /^(\d{8}T\d{6}Z)-([a-z][\w-]*?)-([0-9a-f]{7,40}|none)\.md$/;

export function listIncidents(stateDir: string): IncidentRef[] {
  const dir = path.join(stateDir, 'incidents');
  let names: string[] = [];
  let pending = new Set<string>();
  try {
    names = fs.readdirSync(dir);
  } catch {
    return [];
  }
  try {
    pending = new Set(fs.readdirSync(path.join(dir, 'pending')));
  } catch {
    /* nothing waiting */
  }
  return names
    .map((file) => {
      const m = INCIDENT_FILE.exec(file);
      if (!m) return null;
      const at = m[1].replace(/^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/, '$1-$2-$3T$4:$5:$6Z');
      return { file, at, stage: m[2], tag: m[3] === 'none' ? '' : m[3], sent: !pending.has(file) };
    })
    .filter((x): x is IncidentRef => x !== null)
    .sort((a, b) => b.at.localeCompare(a.at));
}

/** Only a file the listing produced can be read, so no path can be smuggled in. */
export function readIncident(stateDir: string, file: string): string | null {
  if (!listIncidents(stateDir).some((i) => i.file === file)) return null;
  return fs.readFileSync(path.join(stateDir, 'incidents', file), 'utf8');
}

export async function probe(url: string, timeoutMs: number, host?: string): Promise<string> {
  try {
    const res = await fetch(url, { signal: AbortSignal.timeout(timeoutMs), headers: host ? { host } : {} });
    const body = (await res.text()).slice(0, 300).replace(/\s+/g, ' ');
    return `${res.status} ${body}`.trim();
  } catch (err) {
    return `unreachable (${(err as Error).name === 'TimeoutError' ? 'timeout' : (err as Error).message})`;
  }
}

export class ProductionReader {
  private cache = new TtlCache();
  private s: Settings;

  constructor(settings: Settings) {
    this.s = settings;
  }

  private state = (name: string) => readState(this.s.state, name);

  commitMessage(sha: string): Promise<string> {
    if (!SHA.test(sha)) return Promise.resolve('');
    return this.cache.get(`msg:${sha}`, 3_600_000, async () => {
      const res = await run('git', ['-C', this.s.repo, 'log', '-1', '--format=%s', sha], { timeoutMs: 5_000 });
      return res.ok ? res.stdout.trim() : '';
    });
  }

  images(): Promise<{ tag: string; created: string; size: string }[]> {
    return this.cache.get('images', 15_000, async () => {
      const res = await run(this.s.docker, ['images', '--format', '{{.Tag}}\t{{.CreatedSince}}\t{{.Size}}', this.s.imageName], { timeoutMs: 10_000 });
      if (!res.ok) return [];
      return res.stdout
        .split('\n')
        .filter(Boolean)
        .map((l) => l.split('\t'))
        .filter(([tag]) => TAG.test(tag))
        .map(([tag, created, size]) => ({ tag, created, size }));
    });
  }

  containers(): Promise<{ up: boolean; containers: ContainerInfo[] }> {
    return this.cache.get('containers', 3_000, async () => {
      const res = await run(
        this.s.docker,
        ['ps', '-a', '--filter', `label=com.docker.compose.project=${this.s.composeProject}`, '--format', '{{json .}}'],
        { timeoutMs: 10_000 }
      );
      if (!res.ok) return { up: false, containers: [] };
      const containers = res.stdout
        .split('\n')
        .filter(Boolean)
        .map((l) => JSON.parse(l) as { Names: string; Image: string; State: string; Status: string; Labels: string })
        .map((c) => ({
          name: c.Names,
          service: /(?:^|,)com\.docker\.compose\.service=([^,]+)/.exec(c.Labels)?.[1] ?? '',
          image: c.Image,
          state: c.State,
          status: c.Status,
        }))
        .sort((a, b) => a.service.localeCompare(b.service));
      return { up: true, containers };
    });
  }

  /** The admin port's readiness and the public health route, as hb status checks them. */
  health(): Promise<{ ready: string; public: string }> {
    return Promise.all([
      this.cache.get('health:ready', 5_000, () => probe(`http://127.0.0.1:${this.s.adminPort}${this.s.readyPath}`, 4_000)),
      this.cache.get('health:public', 30_000, () =>
        this.s.domain ? probe(`https://${this.s.domain}${this.s.healthPath}`, 8_000) : Promise.resolve('no domain configured')
      ),
    ]).then(([ready, pub]) => ({ ready, public: pub }));
  }

  /**
   * Is the auto-deploy watcher (hb agents install watch) loaded? A launchd
   * agent on macOS; on Linux a systemd user timer, which is what is started
   * (the service it runs is inactive between polls).
   */
  private async watcherLoaded(): Promise<boolean> {
    const label = `${this.s.agentPrefix}.watch`;
    if (process.platform === 'linux') {
      return (await run('systemctl', ['--user', 'is-active', '--quiet', `${label}.timer`], { timeoutMs: 5_000 })).ok;
    }
    return (await run('launchctl', ['print', `gui/${os.userInfo().uid}/${label}`], { timeoutMs: 5_000 })).ok;
  }

  snapshot(): Promise<ProductionState> {
    return this.cache.get('snapshot', 3_000, () => this.load());
  }

  private async load(): Promise<ProductionState> {
    const s = this.state;
    const currentTag = s('current-tag');
    const [docker, images, health, watcher, branchSha, currentMessage] = await Promise.all([
      this.containers(),
      this.images(),
      this.health(),
      this.cache.get('watcher', 30_000, () => this.watcherLoaded()),
      this.cache.get('branch', 30_000, async () => {
        const res = await run('git', ['-C', this.s.repo, 'rev-parse', '--verify', '--quiet', `origin/${this.s.branch}`], { timeoutMs: 5_000 });
        return res.ok ? res.stdout.trim() : '';
      }),
      this.commitMessage(s('current-sha') || currentTag),
    ]);

    let pending = 0;
    try {
      pending = fs.readdirSync(path.join(this.s.state, 'incidents', 'pending')).filter((f) => f.endsWith('.md')).length;
    } catch {
      /* none */
    }

    return {
      app: this.s.app,
      domain: this.s.domain,
      branch: this.s.branch,
      currentTag,
      currentSha: s('current-sha'),
      currentMessage,
      previousTag: s('previous-tag'),
      lastGoodTag: s('last-good-tag'),
      activeColor: s('active-color') === 'green' ? 'green' : 'blue',
      colorTags: { blue: s('tag-blue'), green: s('tag-green') },
      deployedAt: s('deployed-at'),
      autodeployPaused: fs.existsSync(path.join(this.s.state, 'autodeploy-paused')) ? s('autodeploy-paused') || 'paused' : null,
      offline: fs.existsSync(path.join(this.s.state, 'offline')),
      watcherLoaded: watcher,
      deployLock: fs.existsSync(path.join(this.s.state, 'deploy.lock')),
      branchSha,
      failedReleases: [...failedReleases(this.s.state)].map(([tag, v]) => ({ tag, ...v })).sort((a, b) => b.at.localeCompare(a.at)),
      incidents: listIncidents(this.s.state),
      pendingIncidentReports: pending,
      containers: docker.containers,
      images,
      health,
      dockerUp: docker.up,
    };
  }

  /** Tags that have served production at some point, as far as the state can tell. */
  everLive(): Set<string> {
    const tags = new Set<string>();
    for (const n of ['current-tag', 'previous-tag', 'last-good-tag', 'tag-blue', 'tag-green']) {
      const v = readState(this.s.state, n);
      if (v) tags.add(v);
    }
    try {
      for (const f of fs.readdirSync(this.s.state)) {
        const m = /^post-release-checked-([0-9a-f]{12})$/.exec(f);
        if (m) tags.add(m[1]);
      }
    } catch {
      /* none */
    }
    return tags;
  }
}
