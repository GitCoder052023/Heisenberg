# Monitoring

`hb obs` runs Prometheus, Alertmanager (to Telegram), Loki, Grafana Alloy,
Grafana and a few exporters as a compose project of their own, beside the app.
It watches the app stack and never starts, stops or reconfigures it: stop it
all and the backend serves exactly as before.

```bash
hb obs init          # ~/.heisenberg/<app>/observability.env (600): Grafana password, Telegram fields
$EDITOR ~/.heisenberg/<app>/observability.env    # add TELEGRAM bot token and chat id
hb obs up            # render, validate every config with the real binaries, start
hb obs status        # containers, scrape targets, probes, firing alerts
hb obs test-alert    # one alert through Alertmanager to Telegram
```

Grafana is at <http://127.0.0.1:3000> (from another device:
`ssh -N -L 3000:127.0.0.1:3000 you@this-mac.local`).

## What it watches

| Area | Examples of alerts |
| --- | --- |
| Availability | the public endpoint, origin readiness, the tunnel, TLS expiry, any extra `observability.probeUrls` |
| Containers | an app container missing, restarting, crash-looping, OOM-killed or near its memory limit |
| Logs | gateway 5xx, app error lines (JSON levels or plain text), lines matching `app.crashPattern` |
| Host | both disks filling up |
| Deploys | a failed release, incident reports waiting to reach GitHub, planned downtime (which mutes the alerts that would follow from it) |
| Redis | when `redis.enabled` |
| Your app | its own Prometheus endpoint, when `app.metricsPath` is set |

Dashboards: overview, probes, gateway, containers, logs, host, app, Redis.

Alert rules have unit tests (`promtool test rules`), and `hb obs render
--check` validates every rendered config with the pinned binaries in
throwaway containers with no network.

## How it is isolated

- Only Grafana, Prometheus and Alertmanager publish ports, on `127.0.0.1`.
- The stack reaches the gateway's admin port and the tunnel's metrics through
  the Mac's loopback (`host.docker.internal`), not by joining the app's
  network, so nothing in it can reach the app containers past the gateway.
  Only the Redis exporter joins the app's internal network.
- The Docker socket is reachable only through a read-only (GET) proxy.
- Containers are read-only, drop every capability and run with limits; images
  are pinned by digest. Secrets are rendered per service into a mode-700 directory.
- Only the app's and the monitoring stack's own containers are collected.

## Retention

Logs: `observability.logRetentionDays` (30). Metrics: `observability.metricsRetentionDays` (30) or
`observability.metricsRetentionSize` (8GB), whichever comes first. `hb obs down` keeps
the data volumes; never `docker compose down -v` this project.

## Its limit

It runs on the Mac it watches, so it goes silent when the Mac does. The
[edge Worker](edge.md)'s uptime check covers that from outside.
