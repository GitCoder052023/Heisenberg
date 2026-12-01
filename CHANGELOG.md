# Changelog

All notable changes to this project are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed
- **Breaking:** the configuration is now a JSON manifest, `heisenberg.json`,
  checked against `schema/heisenberg.schema.json`. `heisenberg.env` is no longer
  read; `hb config --migrate` converts it. Switches are `true`/`false`, lists
  are arrays, and problems name manifest keys (`app.port`). `HB_*` environment
  variables still override any setting for one run.
- **Breaking:** the env policy moves into the manifest as `envPolicy`, so it is
  committed with the app. `policy.env` is no longer read; `--migrate` folds it in.

### Added
- Editor completion and descriptions for every key through the manifest's `$schema`.
- Manifest errors give the line and column, refuse duplicate keys, trailing
  commas and comments, and suggest the nearest key for a misspelt one.
- `hb config --get` takes a manifest path as well as a variable name.
- `docs/manifest.md`.

### Fixed
- An environment override containing a newline broke every command.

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
