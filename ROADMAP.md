# Roadmap

## v0.1 (this release)
- [x] `hb init`, `hb doctor`, `hb config`: one config file, validated, with documented defaults
- [x] Runtime stack: blue/green app colours, hardened nginx gateway, optional Redis, env policy guard
- [x] Deploy engine: CI gate, build or reuse the CI-tested image, health, warm-up, cutover, smoke, soak, automatic revert, incidents
- [x] Host layer: Cloudflare Tunnel, launchd agents, resource governor, pf anchor, hardening, pause/resume, verify
- [x] Optional edge Worker: maintenance answer when the Mac is offline, planned downtime, uptime checks
- [x] Observability stack (Prometheus, Alertmanager → Telegram, Loki, Grafana)
- [x] On-demand self-hosted CI runners

## Next
- Linux hosts (systemd units, nftables) alongside macOS
- A Homebrew tap: `brew install heisenberg`
- Several apps on one Mac with one shared gateway
- Database backups for apps that keep their database on the Mac
- `hb migrate`: move a running app to a cloud server with the same deploy model

Ideas and votes are welcome in GitHub issues.
