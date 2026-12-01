# Architecture

Two invariants hold everything up:

1. **Nothing on the host listens on a routable address.** `cloudflared` dials
   out to Cloudflare and requests come back down that connection. No port
   forwarding, no static IP, and the home address is never in DNS.
2. **Only the gateway publishes a port, and only on `127.0.0.1`.** The app and
   Redis publish nothing; they are reachable only inside their compose networks.

## The life of a request

| # | Where | What happens |
| --- | --- | --- |
| 1 | DNS | `api.example.com` resolves to Cloudflare, not to your machine |
| 2 | Cloudflare | TLS ends, WAF and DDoS protection apply, `CF-Connecting-IP` is set (and any client copy stripped) |
| 3 | Edge Worker (optional) | Passes the request on, or answers 503 when the host is paused or unreachable |
| 4 | Tunnel | Down the existing outbound connection to `cloudflared` on the host |
| 5 | `cloudflared` | To `http://127.0.0.1:<ports.gateway>`, keeping the original `Host` |
| 6 | nginx | Unknown `Host`: connection closed (444). Real client IP taken from `CF-Connecting-IP`, trusted only from the compose subnet and loopback |
| 7 | nginx | Method allow-list, scanner paths and dotfiles dropped, blocked prefixes 404, rate limit, body cap |
| 8 | nginx | Proxies to the live colour, re-setting `X-Forwarded-For` to the one real address |
| 9 | App | Answers; nginx adds security headers on the way out |

## On the host (your Mac or Linux box)

```
~/.heisenberg/<app>/
  app.env            the app's secrets (600)
  policy.env         optional env policy
  edge.env           optional edge Worker token (600)
  repo/              production checkout of your repository
  config/            rendered compose file, gateway, redis, guard (700)
  state/             active colour, tags, last good, failed releases,
                     incidents, the deploy lock, the governor's budget
~/Library/LaunchAgents/io.heisenberg.<app>.{tunnel,watch,governor}.plist
~/Library/Logs/heisenberg/<app>/{tunnel,watch,governor}.log
~/.cloudflared/hb-<app>.yml   the tunnel's config
```

## The compose project `hb-<app>`

| Service | Published | Notes |
| --- | --- | --- |
| `nginx` | `127.0.0.1:8090` (public side), `127.0.0.1:8091` (admin) | read-only, minimal capabilities |
| `app-blue`, `app-green` | nothing | one shared definition; only the live colour runs between deploys |
| `redis` (optional) | nothing | internal network with no route out, password, dangerous commands disabled |

Networks: `edge` (pinned subnet, nginx and the app) and `internal` (no route
out; the app and Redis).

## The code

`bin/hb` loads three files: `core` (output, the module loader, templates),
`config` (precedence and validation) and `cli` (the dispatcher). Each command
is one file in `lib/commands/`; it names the modules it uses with `hb_use`,
and each module names its own dependencies the same way:

| Module | Concern |
| --- | --- |
| `state` | what is live: colours, tags, failed-release markers |
| `lock` | one deploy at a time; stale locks are taken over |
| `compose` | the only way anything talks to Docker Compose |
| `stack`, `gateway` | rendering the compose file, nginx, Redis, the guard |
| `checkout`, `images`, `github` | source, image provenance, the CI gate |
| `probe`, `gates`, `release` | readiness, smoke and soak, moving traffic |
| `policy`, `incident` | the env policy; incident reports, redacted |
| `host`, `edge`, `stackcheck` | the agents (launchd on macOS, systemd on Linux), the tunnel and the firewall (pf or nftables); the edge Worker; Docker-backed config checks |
