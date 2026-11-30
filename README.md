# Heisenberg

**Production-grade self-hosting for your backend on a Mac you already own — for the
months when you have few users and no reason to pay for a cloud server.**

Heisenberg runs a Dockerised backend on a Mac (Apple Silicon) behind a Cloudflare
Tunnel and gives it what a real production setup has:

- **Nothing exposed.** The Mac dials *out* to Cloudflare. No open ports, no static
  IP, your home address never appears in DNS. Only the gateway publishes a port,
  and only on `127.0.0.1`.
- **Zero-downtime blue/green deploys.** The new version starts beside the old one,
  is health-checked, warmed up and smoke-tested, then traffic switches. A bad
  release rolls itself back and opens a GitHub issue.
- **Deploys gated on CI.** Ship a commit only when its CI check passed, and run
  the exact image CI tested.
- **A hardened gateway.** nginx with real-client-IP handling, rate limits, host
  and method allow-lists, body caps and security headers.
- **Shares the machine politely.** A resource governor gives the backend whatever
  CPU the person at the keyboard is not using.
- **Monitoring and alerts.** Prometheus, Loki, Grafana and Alertmanager → Telegram,
  with alert rules and dashboards included.
- **Optional on-demand CI runners** on the same Mac, started only when GitHub has
  work queued, and stopped when it doesn't.

It is extracted from the setup that runs a real SaaS backend in production, along
with its tests and the list of bugs it has already caused (and how each was fixed).

## The command

```bash
hb init        # write heisenberg.env and an env-file template
hb doctor      # check Docker, disk, binaries, power settings
hb deploy      # blue/green deploy of the latest passing commit
hb rollback    # back to the previous image in seconds
hb status      # what is live, and does it match git
hb pause       # planned downtime: tunnel off, monitor told
```

`hb` is short for Heisenberg; `heisenberg` works too.

## When to use it, and when to stop

Use it while your users fit on one machine and some downtime is acceptable. Move
to a cloud server when you need redundancy, a data-centre uplink, or a backend
that sits next to your database. Heisenberg's deploy model is built to move with you
(see `docs/`).

## Status

Pre-release. See [PLAN.md](PLAN.md) for the roadmap to v0.1.

## License

MIT — see [LICENSE](LICENSE).
