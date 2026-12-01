# Changelog

All notable changes to this project are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed
- The manifest's `launchd` section is now `agents` (`dir`, `labelPrefix`): the
  same settings, for launchd or systemd.
- **Breaking:** the configuration is now a JSON manifest, `heisenberg.json`,
  checked against `schema/heisenberg.schema.json`. `heisenberg.env` is no longer
  read; `hb config --migrate` converts it. Switches are `true`/`false`, lists
  are arrays, and problems name manifest keys (`app.port`). `HB_*` environment
  variables still override any setting for one run.
- **Breaking:** the env policy moves into the manifest as `envPolicy`, so it is
  committed with the app. `policy.env` is no longer read; `--migrate` folds it in.

### Added
- **Linux support**, alongside macOS: any systemd distribution (Ubuntu 22.04+,
  Debian 12+, Fedora, Arch...) with Docker Engine or Docker Desktop. The agents
  are systemd user units (with a lingering check), `hb firewall` uses nftables,
  `hb harden`, `hb doctor` and the governor have Linux equivalents, CI runners
  build for x86_64 and arm64, and the monitoring stack reads the host's own
  metrics. On Docker Engine, the gateway's admin port and cloudflared's metrics
  are also bound to the bridge address containers reach the host at.
  See docs/linux.md.
- `tests/linux/run.sh` runs the offline suites on Linux from any machine with
  Docker; CI runs them, and real Docker end-to-end deploys, on Ubuntu.
- `hb dash`: a deployments dashboard on this Mac only (`http://hb.localhost:8092`):
  every commit from push to live with its CI jobs, failing tests pulled to the
  top and live job logs, each deploy stage by stage, production's state,
  incidents, the CI runners and an activity log, with buttons that run `hb`
  commands (none can skip the CI gate). Token and session sign-in, loopback
  only. `hb agents install dash` keeps it running.
- `hb mcp`: an MCP server (stdio, no dependencies) that gives AI agents the
  dashboard's view and actions as tools; `hb mcp config` prints the
  registration for Claude Code and other clients.
- `hb skill install`: an agent skill for operating Heisenberg safely.
- `hb config --json`, every setting as one JSON object; `ports.dashboard`.
- `hb doctor` checks the Node version the dashboard and MCP server need.
- Editor completion and descriptions for every key through the manifest's `$schema`.
- Manifest errors give the line and column, refuse duplicate keys, trailing
  commas and comments, and suggest the nearest key for a misspelt one.
- `hb config --get` takes a manifest path as well as a variable name.
- `docs/manifest.md`.

### Fixed
- An environment override containing a newline broke every command.
- File modes and ages were read with `stat -f` first, which GNU userland
  accepts with another meaning; GNU's `stat -c` now comes first.
- `hb status` and `hb verify` printed `000000` instead of `000` for an
  endpoint that did not answer.

## [0.1.0] - 2026-12-01

First public release.

### Added
- `hb` CLI (`heisenberg` as a long alias) with `init`, `doctor`, `config`, `render`, `policy`,
  `deploy`, `rollback`, `status`, `logs`, `watch`, `tunnel`, `agents`, `verify`, `pause`,
  `resume`, `firewall`, `harden`, `edge`, `obs` and `runners`.
- Blue/green deploys with health, warm-up, smoke and soak gates and automatic revert.
- Hardened nginx gateway, env policy checked on the host and inside the container.
- Cloudflare Tunnel setup, launchd agents, resource governor, optional pf anchor.
- Optional Cloudflare Worker for planned downtime, offline answers and uptime checks.
- Observability stack and on-demand self-hosted CI runners.
- Offline test suites and an end-to-end suite that deploys a real app on Docker.
