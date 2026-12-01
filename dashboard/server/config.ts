import fs from 'node:fs';
import path from 'node:path';
import type { Settings } from '../../lib/node/hb.ts';

/**
 * The dashboard runs on the Mac that serves production and can start a deploy
 * or a rollback, so its own settings are few and strict: the token lives in a
 * file only you can read, outside any repository, and the server answers on
 * loopback only. Everything else comes from hb's settings.
 */
export const MIN_TOKEN_LENGTH = 32;

/**
 * The one address the dashboard is opened at. Its own host name, so the
 * session cookie goes to no other app: cookies ignore ports, and plain
 * localhost is shared with every dev server on the Mac. macOS resolves
 * *.localhost to the loopback.
 */
export const APP_HOST = 'hb.localhost';

export interface DashConfig {
  port: number;
  token: string;
  tokenFile: string;
  dataDir: string;
  distDir: string;
  cookie: string;
  allowedOrigins: string[];
}

export class DashConfigError extends Error {}

export function parseEnv(text: string): Record<string, string> {
  const env: Record<string, string> = {};
  for (const line of text.split(/\r?\n/)) {
    const m = /^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/.exec(line);
    if (m) env[m[1]] = m[2].replace(/^(['"])(.*)\1$/, '$2');
  }
  return env;
}

function isInside(child: string, parent: string): boolean {
  const rel = path.relative(parent, child);
  return rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel));
}

export function readToken(file: string, forbiddenRoots: string[]): string {
  if (!fs.existsSync(file)) throw new DashConfigError(`no dashboard token at ${file}; hb dash creates it`);
  const real = fs.realpathSync(file);
  for (const root of forbiddenRoots) {
    if (root && isInside(real, fs.existsSync(root) ? fs.realpathSync(root) : root)) {
      throw new DashConfigError(`refusing to read the dashboard token from inside a repository (${file})`);
    }
  }
  const mode = fs.statSync(real).mode & 0o777;
  if ((mode & 0o077) !== 0) throw new DashConfigError(`${file} is readable by other users (mode ${mode.toString(8)}). Run: chmod 600 ${file}`);
  const token = (parseEnv(fs.readFileSync(real, 'utf8')).HB_DASH_TOKEN || '').trim();
  if (token.length < MIN_TOKEN_LENGTH) throw new DashConfigError(`HB_DASH_TOKEN in ${file} must be at least ${MIN_TOKEN_LENGTH} characters (openssl rand -hex 32)`);
  return token;
}

export function buildConfig(s: Settings, env: NodeJS.ProcessEnv = process.env): DashConfig {
  const port = s.dashPort;
  if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new DashConfigError(`ports.dashboard must be between 1024 and 65535 (got ${port})`);
  const tokenFile = path.join(s.root, 'dash.env');
  const appRepo = s.configFile ? path.dirname(s.configFile) : '';
  const token = readToken(tokenFile, [appRepo, s.home]);
  const origins = [`http://${APP_HOST}:${port}`];
  const devPort = Number(env.HB_DASH_DEV_PORT || 0);
  if (Number.isInteger(devPort) && devPort > 0) origins.push(`http://${APP_HOST}:${devPort}`);
  return {
    port,
    token,
    tokenFile,
    dataDir: path.join(s.root, 'dash'),
    distDir: path.resolve(s.home, 'dashboard', 'dist'),
    // One cookie per app: two dashboards on one Mac share the host name.
    cookie: `hb_dash_${s.app.replace(/[^a-z0-9]/g, '_')}`,
    allowedOrigins: origins,
  };
}
