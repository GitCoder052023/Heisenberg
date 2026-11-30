# Changelog

All notable changes to this project are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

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
