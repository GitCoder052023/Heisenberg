import type { Overview } from './types.ts';
import { ActionStore } from './actions.ts';
import { Deployments } from './deployments.ts';
import { GitHub } from './github.ts';
import { loadSettings, type Settings } from './hb.ts';
import { runnersState } from './runners.ts';
import { ProductionReader } from './state.ts';

export * from './types.ts';
export { ACTIONS, ActionError, ActionStore } from './actions.ts';
export { loadSettings, publicSettings, SettingsError, HB_HOME, HB_BIN, type Settings } from './hb.ts';
export { listIncidents, readIncident } from './state.ts';
export { redact, run } from './exec.ts';

/**
 * hb as the dashboard and the MCP server see it: one object per app, built from
 * the settings hb itself resolved. Both servers use this and nothing else, so
 * they cannot disagree about what is live or what an action runs.
 */
export class Hb {
  readonly settings: Settings;
  readonly gh: GitHub;
  readonly production: ProductionReader;
  readonly actions: ActionStore;
  readonly deployments: Deployments;

  constructor(settings: Settings) {
    this.settings = settings;
    this.gh = new GitHub(settings.githubRepo);
    this.production = new ProductionReader(settings);
    this.actions = new ActionStore(settings);
    this.deployments = new Deployments(this.gh, this.production, this.actions, settings);
  }

  static async load(configFile = '', cwd = process.cwd()): Promise<Hb> {
    return new Hb(await loadSettings(configFile, cwd));
  }

  runners() {
    return runnersState(this.gh, this.settings);
  }

  async overview(): Promise<Overview> {
    const [p, r] = await Promise.all([this.production.snapshot(), this.runners().catch(() => null)]);
    const alerts: string[] = [];
    if (!p.dockerUp) alerts.push('Docker is not answering, so the backend is down. Start it with: open -a Docker');
    if (p.deployLock) alerts.push('The deploy lock is held: a deploy or rollback is running.');
    if (p.offline) alerts.push('The backend is offline on purpose (hb pause). hb resume brings it back.');
    if (p.pendingIncidentReports) alerts.push(`${p.pendingIncidentReports} incident report(s) have not reached GitHub yet.`);
    if (p.currentTag && !p.offline && !p.health.ready.startsWith('2')) alerts.push(`Production is not answering ready: ${p.health.ready}`);
    if (r) alerts.push(...r.alerts);
    return {
      app: this.settings.app,
      domain: this.settings.domain,
      production: {
        currentTag: p.currentTag,
        activeColor: p.activeColor,
        autodeployPaused: p.autodeployPaused,
        deployLock: p.deployLock,
        lastGoodTag: p.lastGoodTag,
        offline: p.offline,
      },
      running: this.actions.running(),
      alerts,
      github: this.gh.enabled,
      githubRepo: this.gh.enabled ? this.settings.githubRepo : '',
      ciCheck: this.settings.ciCheck,
      ciRequired: this.settings.ciRequired,
      branch: this.settings.branch,
      imageName: this.settings.imageName,
    };
  }

  /** Forget cached GitHub answers after something changed. */
  invalidate(): void {
    this.deployments.invalidate();
  }
}
