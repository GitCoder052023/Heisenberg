import type { IncomingMessage, ServerResponse } from 'node:http';
import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import { defineConfig, type Plugin } from 'vite';

/**
 * Development only. In use, `hb dash` serves the built UI from dist/ itself, on
 * the same origin as its API, so none of this runs.
 *
 * While developing the UI, this dev server forwards /api to a running `hb dash`
 * and adds NO credentials: the browser signs in and carries the HttpOnly
 * session cookie like it does against the real thing. A proxy that attached
 * the dashboard token would lend it to anything that can reach this port.
 */
const APP_HOST = 'hb.localhost';
const devPort = Number(process.env.HB_DASH_DEV_PORT || 5173);
const apiPort = Number(process.env.HB_DASH_PORT || 8092);
const origin = `http://${APP_HOST}:${devPort}`;

/**
 * One address only. Cookies ignore ports, and plain localhost is shared with
 * every other local app, so the session cookie lives on a host name nothing
 * else uses. Any other Host is redirected there.
 */
function canonicalHost(): Plugin {
  const redirect = (req: IncomingMessage, res: ServerResponse, next: () => void) => {
    if ((req.headers.host || '').toLowerCase() === `${APP_HOST}:${devPort}`) return next();
    res.statusCode = 307;
    res.setHeader('location', `${origin}${req.url || '/'}`);
    res.end();
  };
  return {
    name: 'hb-dash-canonical-host',
    configureServer: (server) => void server.middlewares.use(redirect),
    configurePreviewServer: (server) => void server.middlewares.use(redirect),
  };
}

const proxy = {
  '/api': {
    target: `http://127.0.0.1:${apiPort}`,
    // hb dash answers only a Host naming itself on loopback (that defeats DNS
    // rebinding), so the Host is pinned rather than taken from the browser.
    changeOrigin: false,
    headers: { host: `127.0.0.1:${apiPort}` },
  },
};

export default defineConfig({
  base: '/',
  plugins: [canonicalHost(), react(), tailwindcss()],
  server: { host: '127.0.0.1', port: devPort, strictPort: true, allowedHosts: [APP_HOST], proxy },
  preview: { host: '127.0.0.1', port: devPort, strictPort: true, allowedHosts: [APP_HOST], proxy },
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    // dist/ is committed so nobody has to build; maps would only add weight.
    sourcemap: false,
  },
});
