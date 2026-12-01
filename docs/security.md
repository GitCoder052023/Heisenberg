# Security model

What Heisenberg protects, how, and what it leaves to you.

## Exposure

| Control | How | Verified by |
| --- | --- | --- |
| No inbound ports | `cloudflared` dials out; Cloudflare sends requests back down that connection | `hb verify` (LAN reachability), the e2e suite |
| Loopback-only publishing | only nginx publishes, on `127.0.0.1` | `tests/stack.test.sh`, `hb verify` |
| A latch for the future | optional pf anchor dropping those ports on every interface but `lo0` | `hb firewall status` |
| Unknown hosts get nothing | nginx closes the connection (444) for any `Host` it does not serve; the tunnel forwards the caller's real `Host` so the check stays meaningful | e2e |

Docker Desktop publishes ports from inside its VM, so the macOS application
firewall does not see them. That is why the loopback binding matters, and why
the pf latch filters by port rather than by application.

## The gateway

- The real client address comes from `CF-Connecting-IP`, believed only from the
  compose subnet and loopback. If the subnet and nginx's trust list disagreed,
  every visitor would share one rate-limit bucket; both come from `network.subnet`.
- `X-Forwarded-For` is replaced, never appended to, so the app sees exactly one
  address and clients cannot forge one.
- Rate limits per client IP, with a stricter class for webhook paths; connection
  limits; slow-client timeouts; body cap.
- Methods outside `gateway.methods` get 405. Dotfiles, scanner paths and
  `gateway.blockedPrefixes` never reach the app.
- Readiness and metrics are answered on the admin port only, which is
  loopback-published and restricted to the compose subnet.
- Security headers on every response, including errors.

## Containers

Read-only root filesystems with a small tmpfs, every capability dropped (nginx
gets back only the four it needs), `no-new-privileges`, memory, CPU and process
caps, log rotation. Redis sits on an internal network with no route out,
requires a password, and has `CONFIG`, `FLUSHALL`, `DEBUG` and similar renamed
away. Gateway and Redis images are pinned by digest.

## Secrets

- The app's secrets live in `~/.heisenberg/<app>/app.env`, mode 600, outside any
  repository. `hb doctor` and every deploy refuse looser permissions.
- `heisenberg.json` holds no secrets and is safe to commit; it is checked
  against a schema, and unknown keys are refused rather than ignored.
- The env policy reports variable names, never values; so does the in-container
  guard.
- Incident reports pass logs through a redactor (bearer tokens, JWTs, API key
  shapes, URL passwords, `*_SECRET` / `*_TOKEN` / `*_PASSWORD` values) before
  they are written or sent anywhere.
- Rendered config (which holds the Redis password) is in a mode-700 directory.
- Tunnel credentials are set to mode 600.

## The edge Worker

The control endpoint `/__heisenberg/state` accepts changes only with the bearer
token from `edge.env`, compared in constant time. Reading the state is public
and reveals only "live" or "paused".

## Not covered

- **Your app's own security.** Authentication, authorisation, input
  validation and dependencies are yours.
- **Someone with your user account** can read your secrets and control
  everything; protect the Mac (FileVault, a login password, screen lock).
- **Physical access**, and the security of Docker, macOS and Cloudflare themselves.
- **Availability.** One machine is one machine; see the limits in the README.
