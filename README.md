# Heisenberg

**Production-grade self-hosting for your backend, on a Mac or Linux machine you already own.**

Early on, a startup's backend fits on one machine and a cloud bill is money
better spent elsewhere. Heisenberg runs your Dockerised backend on a Mac or a
Linux box (a spare PC, a home server, a cheap VPS) behind a Cloudflare Tunnel,
with the parts of a real production setup that usually come later:
zero-downtime deploys that roll themselves back, a hardened gateway, deploys
gated on CI, monitoring and alerts. When you outgrow the machine, the same
deploy model moves with you to a bigger one.

```bash
hb init          # describe your app in heisenberg.json
hb doctor        # is this machine ready?
hb tunnel setup  # api.example.com -> this machine, no open ports
hb deploy        # build, prove, cut over, watch, or roll back
```

`hb` is short for Heisenberg; `heisenberg` works too.

---

## What you get

- **Nothing exposed.** The machine dials out to Cloudflare, so there are no open
  ports, no static IP, and your home address never appears in DNS. Only the
  gateway publishes a port, and only on `127.0.0.1`.
- **Zero-downtime blue/green deploys.** The new version starts beside the old
  one and has to answer ready, stay ready, pass a smoke test after cutover and
  survive a soak with synthetic traffic. If any gate fails, traffic moves back
  to the old version, which is still running, and an incident report is filed.
  The end-to-end suite sends hundreds of requests through a live cutover and
  expects none to fail.
- **Deploys gated on CI**, shipping the exact image CI tested when it can.
- **Auto-deploy.** A launchd agent polls your branch, waits for CI, lets a
  burst of pushes settle, deploys, and keeps watching the new release.
- **A hardened gateway.** nginx with the real client IP (trusted only from the
  tunnel's path), rate limits, a stricter class for webhooks, method and host
  allow-lists, body caps, security headers, and readiness/metrics kept off the
  public side.
- **Locked-down containers.** Read-only root filesystems, all capabilities
  dropped, no privilege escalation, CPU, memory and process caps, a private
  network for Redis.
- **An env policy** (`NODE_ENV` required and never `development`,
  `DATABASE_URL` never `localhost`, ...) checked before every deploy and again inside the container at every
  start, so production never boots with development settings.
- **Shares the machine politely.** A resource governor gives the backend whatever
  CPU the person at the keyboard isn't using.
- **Planned downtime.** `hb pause` takes the backend offline on purpose. With
  the optional edge Worker, visitors get a clean 503 with Retry-After instead
  of an error page, and the uptime check knows not to alert.
- **Monitoring.** Prometheus, Loki, Grafana and Alertmanager → Telegram, with
  alert rules and dashboards (`hb obs`).
- **Free CI.** Optional self-hosted GitHub Actions runners on the same machine,
  started only while GitHub has work queued (`hb runners`).
- **A deployments dashboard.** `hb dash` shows every commit from push to live:
  its CI with the failing tests pulled to the top, each deploy stage by stage,
  production's state and the runners, with buttons for deploy, rollback and
  the rest. On this machine only, behind a token.
- **Made for AI agents too.** `hb mcp` is an MCP server that lets Claude Code
  or any MCP client read production and drive deploys and rollbacks through
  the same gates, and `hb skill install` gives agents a skill that knows how
  to operate Heisenberg safely.

## Requirements

- **macOS** 14 or later on Apple Silicon (Intel Macs should work but are
  untested) with [Docker Desktop](https://www.docker.com/products/docker-desktop/),
  **or Linux** with systemd (Ubuntu 22.04+, Debian 12+, Fedora, Arch...) with
  [Docker Engine](https://docs.docker.com/engine/install/) and its compose plugin
- A domain on [Cloudflare](https://www.cloudflare.com/) (the free plan is enough) and `cloudflared`
- Your backend as a Docker image (see [the app contract](#the-app-contract))
- `node` 22.18 or later: optional on macOS (resource governor, dashboard, MCP
  server), required on Linux, where hb also reads its manifest with it
- Optional: `gh` (CI gate, incident issues, runners)

On macOS:

```bash
brew install cloudflared gh node
```

On Linux, install Docker Engine, Node, `cloudflared` and `gh` from their
vendors' packages; [docs/linux.md](docs/linux.md) walks through it, including
the one `loginctl` setting that keeps hb's agents running without a login.

## Install

```bash
git clone https://github.com/GitCoder052023/Heisenberg.git ~/.local/heisenberg
mkdir -p ~/.local/bin && ln -s ~/.local/heisenberg/bin/hb ~/.local/bin/hb
# make sure ~/.local/bin is on your PATH, then:
hb version
```

To update: `git -C ~/.local/heisenberg pull`.

## Quick start

In your app's repository:

```bash
hb init                       # writes heisenberg.json, and ~/.heisenberg/<app>/app.env for secrets
$EDITOR ~/.heisenberg/<app>/app.env
hb doctor                     # fix anything it marks FAIL
hb deploy                     # the first deploy builds and starts everything
cloudflared tunnel login      # once: pick your domain in the browser
hb tunnel setup               # creates the tunnel and the DNS record
hb agents install             # keeps the tunnel, auto-deploy and governor running
hb verify                     # checks the whole path from the internet to your app
```

The full walkthrough is in [docs/quickstart.md](docs/quickstart.md), and
[examples/hello-node](examples/hello-node) is a complete minimal app.

## The app contract

Heisenberg hosts any HTTP backend packaged as a Docker image that:

1. listens on one port inside the container (`app.port`);
2. answers `GET /health` while the process is up, and `GET /ready` with 2xx
   once it can serve (database reachable and so on);
3. takes its configuration from environment variables;
4. shuts down cleanly on `SIGTERM`.

That's all. Your app can use Redis (Heisenberg can run a private one), any
hosted database, and any outside APIs.

## How it works

```
 visitor --https--> Cloudflare edge (TLS, WAF, DDoS)  - - optional edge Worker
                          ^
                          |  outbound tunnel, dialled by cloudflared on the host
                          v
 +---------------------- your Mac or Linux box ----------------------------+
 |  cloudflared --> 127.0.0.1:8090                                         |
 |                    |                                                    |
 |   +------ compose project hb-<app> -------------------------------+     |
 |   |  nginx  (the only published port, on loopback)                |     |
 |   |    +--> app-blue   <- live                                    |     |
 |   |    +--> app-green  <- the next release, proved before cutover |     |
 |   |  redis  (optional; internal network, nothing published)       |     |
 |   +---------------------------------------------------------------+     |
 |  agents (launchd on macOS, systemd on Linux): tunnel, watcher,          |
 |  governor, and optionally the dashboard                                 |
 +-------------------------------------------------------------------------+
```

More in [docs/architecture.md](docs/architecture.md); every deploy gate is
explained in [docs/deploys.md](docs/deploys.md).

## Commands

| | |
| --- | --- |
| `hb init` | Create `heisenberg.json` and the secrets file |
| `hb doctor` | Check the machine: Docker, memory, disk, tools, ports, power or lingering, tunnel |
| `hb config` | Show, `--check` or `--migrate` the settings |
| `hb policy` | Check the secrets file against its env policy |
| `hb render` | Render the stack's config and `--check` it with real nginx and compose |
| `hb deploy` | Ship a commit through every gate, or roll back on failure |
| `hb rollback` | Back to the previous release in seconds, no rebuild |
| `hb status` | What is live, is it healthy, does it match git |
| `hb logs` | App, gateway or Redis logs |
| `hb watch` | One auto-deploy poll (run by launchd); `pause` / `resume` auto-deploy |
| `hb tunnel` | Set up and inspect the Cloudflare Tunnel |
| `hb agents` | Install, remove or inspect the launchd agents |
| `hb verify` | End-to-end check from the internet to the app |
| `hb pause` / `hb resume` | Planned downtime |
| `hb edge` | The optional Cloudflare Worker |
| `hb obs` | The monitoring stack |
| `hb runners` | On-demand self-hosted CI runners |
| `hb firewall` | Optional pf anchor latching the published ports shut |
| `hb harden` | Show (and with `--apply`, set) server-friendly macOS settings |
| `hb dash` | The deployments dashboard, at `http://hb.localhost:8092` |
| `hb mcp` | The MCP server for AI agents; `hb mcp config` prints how to register it |
| `hb skill` | Install the Heisenberg skill for AI agents |

`hb help <command>` explains any of them.

## Configuration

One file, `heisenberg.json`, in your repository: the app's manifest, safe to
commit. Secrets live outside any repository, in `~/.heisenberg/<app>/app.env`
(mode 600).

```json
{
  "$schema": "https://raw.githubusercontent.com/GitCoder052023/Heisenberg/main/schema/heisenberg.schema.json",
  "name": "shop",
  "domain": "api.shop.example",
  "app": { "port": 3000, "command": "node server.js" },
  "source": { "git": "https://github.com/acme/shop.git", "branch": "main" },
  "resources": { "cpus": 2, "memory": "1g" },
  "ci": { "required": true, "check": "test" },
  "envPolicy": {
    "require": ["NODE_ENV", "DATABASE_URL"],
    "forbid": { "NODE_ENV": "development" }
  }
}
```

Anything left out takes its default. The `$schema` line gives your editor
completion and a description of every key; the same schema checks the file
before every command, so a typo is an error that names the nearest real key,
never a setting silently ignored. [docs/manifest.md](docs/manifest.md) is the
guide, and `hb config` prints what is in effect.

Every key also has an environment variable that overrides it for one run:
`HB_SOAK_SECONDS=10 hb deploy`. Coming from 0.1's `heisenberg.env`?
`hb config --migrate` converts it.

## Dashboard

```bash
hb dash            # or, in the background: hb agents install dash
hb dash login      # opens http://hb.localhost:8092, signed in
```

Deployments, each commit's CI and deploy stages, production, the CI runners
and an activity log, with buttons that run `hb` commands. Nothing to npm
install. [docs/dashboard.md](docs/dashboard.md) has the details and the
security model.

## AI agents

```bash
hb mcp config                    # prints the registration for your client, e.g.
claude mcp add heisenberg -- hb --config "$PWD/heisenberg.json" mcp
hb skill install                 # the skill, into ~/.claude/skills
```

The MCP server gives an agent the dashboard's view and its actions as tools:
deployments, CI job logs, production, incidents, app logs; deploy, rollback,
auto-deploy, planned downtime, runners. Every change is an `hb` command with
every gate intact, and nothing can skip the CI gate. See
[docs/agents.md](docs/agents.md).

## Security

The model, and what Heisenberg does and does not protect against, is in
[docs/security.md](docs/security.md). To report a vulnerability, see
[SECURITY.md](SECURITY.md).

## Know the limits

Heisenberg is honest about what one machine can be:

- **One machine, no redundancy.** A dead disk or a long power cut is an outage.
  Keep your data in a managed database, or back it up.
- **The backend is offline while the machine sleeps or is off.** Use `hb pause`
  when that is planned.
- **On a Mac, Docker Desktop starts only once someone logs in after a reboot**,
  and with FileVault on, macOS cannot log in by itself. On Linux, Docker Engine
  starts at boot, and hb's agents do too once lingering is on.
- **A home uplink is slow outbound.** Every response travels through it.
- **A fanless laptop slows down under sustained load.** Size from a load test,
  not from the core count.
- **Distance to your database adds latency to every query.** That, more than
  CPU, is usually what tells you it is time to move to a server next to it.

## Contributing

Issues and pull requests are welcome; start with
[CONTRIBUTING.md](CONTRIBUTING.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md). The plan ahead is in
[ROADMAP.md](ROADMAP.md).

## License

[MIT](LICENSE)
