/**
 * Heisenberg edge worker -- runs at Cloudflare, in front of your Mac.
 *
 * Rendered and deployed with `hb edge` (see docs/edge.md). It does three things:
 *
 *   1. Passes every request to the Mac. When the Mac cannot be reached (it is
 *      asleep, offline, rebooting), it answers 503 with Retry-After instead of
 *      Cloudflare's error page, so clients back off and retry cleanly.
 *   2. Knows about planned downtime. `hb pause` POSTs to /__heisenberg/state;
 *      until `hb resume`, visitors get the maintenance answer without a trip
 *      to the origin, and the uptime check stays quiet.
 *   3. Checks uptime from outside (cron), because monitoring that runs on the
 *      Mac goes silent exactly when the Mac does. Alerts go to Telegram.
 *
 * Bindings (wrangler.toml): KV namespace HB_KV; vars APP_NAME, HEALTH_PATH;
 * secrets HB_EDGE_TOKEN, and optionally TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID.
 */

const STATE_KEY = 'state';
// Statuses that mean "the origin could not be reached": Cloudflare's own 52x
// and 530 (tunnel down), and 502/504 from cloudflared or nginx when the app
// is gone. 503 is deliberately absent: an app may shed load with its own 503
// and Retry-After, and that answer must reach the client unchanged.
const ORIGIN_DOWN = new Set([502, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530]);

async function readState(env) {
  const raw = await env.HB_KV.get(STATE_KEY);
  if (!raw) return { mode: 'live' };
  try { return JSON.parse(raw); } catch { return { mode: 'live' }; }
}

async function writeState(env, state) {
  await env.HB_KV.put(STATE_KEY, JSON.stringify(state));
}

// Constant-time comparison, so the token cannot be guessed byte by byte.
function sameToken(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function unavailable(request, env, reason) {
  const wantsHtml = (request.headers.get('accept') || '').includes('text/html');
  const headers = {
    'retry-after': '120',
    'cache-control': 'no-store',
    'x-heisenberg': reason,
  };
  if (wantsHtml) {
    const name = env.APP_NAME || 'This service';
    const body = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">` +
      `<title>Back soon</title><body style="font:16px system-ui;max-width:32rem;margin:15vh auto;padding:0 1rem">` +
      `<h1 style="font-weight:600">Back soon</h1><p>${escapeHtml(name)} is briefly unavailable` +
      `${reason === 'maintenance' ? ' for planned maintenance' : ''}. Please try again in a few minutes.</p>`;
    return new Response(body, { status: 503, headers: { ...headers, 'content-type': 'text/html; charset=utf-8' } });
  }
  return new Response(JSON.stringify({ error: 'unavailable', reason, retry_after_s: 120 }), {
    status: 503,
    headers: { ...headers, 'content-type': 'application/json' },
  });
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

async function handleControl(request, env) {
  if (request.method === 'GET') {
    const state = await readState(env);
    return Response.json({ mode: state.mode, since: state.at || null });
  }
  if (request.method !== 'POST') return new Response(null, { status: 405 });
  const auth = request.headers.get('authorization') || '';
  if (!env.HB_EDGE_TOKEN || !sameToken(auth.replace(/^Bearer /, ''), env.HB_EDGE_TOKEN)) {
    return new Response(null, { status: 401 });
  }
  let body = {};
  try { body = await request.json(); } catch {}
  const at = new Date().toISOString();
  if (body.action === 'pause') {
    await writeState(env, { mode: 'paused', reason: String(body.reason || '').slice(0, 200), at });
  } else if (body.action === 'resume') {
    await writeState(env, { mode: 'live', at });
  } else {
    return new Response(JSON.stringify({ error: 'action must be pause or resume' }), { status: 400 });
  }
  return Response.json({ ok: true, action: body.action, at });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/__heisenberg/state') return handleControl(request, env);

    const state = await readState(env);
    if (state.mode === 'paused') return unavailable(request, env, 'maintenance');

    try {
      const response = await fetch(request);
      if (ORIGIN_DOWN.has(response.status)) return unavailable(request, env, 'origin-unreachable');
      return response;
    } catch {
      return unavailable(request, env, 'origin-unreachable');
    }
  },

  async scheduled(_event, env, ctx) {
    ctx.waitUntil(checkUptime(env));
  },
};

// --- Uptime check (cron) ------------------------------------------------------
async function checkUptime(env) {
  const state = await readState(env);
  if (state.mode === 'paused') return;

  let ok = false;
  let detail = '';
  try {
    const res = await fetch(`https://${env.SERVER_NAME}${env.HEALTH_PATH || '/health'}`, {
      headers: { 'user-agent': 'heisenberg-uptime' },
      cf: { cacheTtl: 0 },
    });
    ok = res.status >= 200 && res.status < 300;
    detail = `HTTP ${res.status}`;
  } catch (err) {
    detail = String(err && err.message ? err.message : err);
  }

  const failures = ok ? 0 : (state.failures || 0) + 1;
  const wasDown = state.down === true;
  // Two failed checks in a row before alerting: one blip is not an outage.
  const down = failures >= 2;
  if (down && !wasDown) {
    await notify(env, `🔴 ${env.APP_NAME}: ${env.SERVER_NAME} is DOWN (${detail}), checked from Cloudflare.`);
  } else if (!down && wasDown) {
    await notify(env, `🟢 ${env.APP_NAME}: ${env.SERVER_NAME} is back up.`);
  }
  // Write only on change: KV writes are the scarce resource on the free plan.
  if (failures !== (state.failures || 0) || down !== wasDown) {
    await writeState(env, { ...state, mode: 'live', failures, down, checked_at: new Date().toISOString(), detail });
  }
}

async function notify(env, text) {
  if (!env.TELEGRAM_BOT_TOKEN || !env.TELEGRAM_CHAT_ID) return;
  await fetch(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/sendMessage`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ chat_id: env.TELEGRAM_CHAT_ID, text, disable_web_page_preview: true }),
  });
}
