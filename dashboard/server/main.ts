// hb dash: the deployments dashboard's server.
//
//   node dashboard/server/main.ts --config /abs/path/heisenberg.json
//
// Started by `hb dash` (or its launchd agent). It serves the API and the built
// UI on 127.0.0.1:<ports.dashboard>, opened at http://hb.localhost:<port>.
import { Hb, SettingsError } from '../../lib/node/index.ts';
import { APP_HOST, buildConfig, DashConfigError } from './config.ts';
import { createApp } from './app.ts';

function arg(name: string): string {
  const i = process.argv.indexOf(name);
  return i > 0 ? (process.argv[i + 1] ?? '') : '';
}

try {
  const hb = await Hb.load(arg('--config'));
  const cfg = buildConfig(hb.settings);
  const server = createApp(hb, cfg);
  server.on('error', (err: NodeJS.ErrnoException) => {
    console.error(err.code === 'EADDRINUSE' ? `[hb dash] port ${cfg.port} is already in use (ports.dashboard)` : `[hb dash] ${err.message}`);
    process.exit(1);
  });
  server.listen(cfg.port, '127.0.0.1', () => {
    console.log(`[hb dash] ${hb.settings.app}: http://${APP_HOST}:${cfg.port} (loopback only)`);
    console.log(`[hb dash] state ${hb.settings.state}; actions in ${hb.actions.dir}`);
  });
  for (const sig of ['SIGINT', 'SIGTERM'] as const) {
    // Actions run detached and finish on their own; stopping the dashboard stops only the dashboard.
    process.on(sig, () => server.close(() => process.exit(0)));
  }
} catch (err) {
  if (err instanceof SettingsError || err instanceof DashConfigError) {
    console.error(`[hb dash] ${err.message}`);
    process.exit(1);
  }
  throw err;
}
