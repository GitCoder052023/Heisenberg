# heisenberg.json, for an agent editing it

The authority is `schema/heisenberg.schema.json` in the Heisenberg checkout
(`hb skill path` is `<checkout>/skills/heisenberg`): every key with its type,
default, meaning and the `HB_*` variable it sets. The manifest names it in its
`$schema` line. Only `name` and `domain` are required; leave out anything that
should keep its default.

## Sections

| Section | Keys |
| --- | --- |
| top level | `name` (the app's slug), `domain` (public hostname) |
| `app` | `port`, `healthPath`, `readyPath`, `readyMatch`, `command`, `user`, `readOnly`, `crashPattern`, `metricsPath` |
| `source` | `git`, `branch`, `githubRepo` (`owner/name`; needed for the CI gate, incidents, runners) |
| `build` | `dockerfile`, `context`, `image`, `keep`, `reuseTestedImage`, `labelPrefix` |
| `resources` | `cpus`, `memory`, `minCpus`, `hostReserveCpus`, `pids`, `tmpfs` |
| `ports` | `gateway`, `admin`, `tunnelMetrics`, `dashboard`, `grafana`, `prometheus`, `alertmanager` (all on 127.0.0.1) |
| `network` | `subnet` |
| `gateway` | `rate`, `burst`, `connLimit`, `maxBody`, `methods`, `blockedPrefixes`, `securityContact`, `hsts`, `csp`, `image`, `webhooks` |
| `redis` | `enabled`, `maxMemory`, `memoryLimit`, `eviction`, `image` |
| `ci` | `required`, `check` (the check-run name deploys wait for), `maxWaitMinutes` |
| `deploy` | `readySeconds`, `warmupProbes`, `warmupSeconds`, `smoke`, `soakSeconds`, `soakProbes`, `soakMax5xx`, `lockWaitSeconds` |
| `incidents` | `github`, `labels` |
| `autoDeploy` | `intervalSeconds`, `settleSeconds` |
| `envPolicy` | `require`, `forbid`, `requireMatch`, `forbidMatch`, `minLength` |
| `paths` | `root`, `repo`, `state`, `rendered`, `envFile`, `logDir` |
| `stack`, `tunnel`, `agents`, `bin`, `doctor` | names and locations on this machine; the defaults suit almost everyone |
| `observability`, `edge`, `runners` | the optional monitoring stack, edge Worker and CI runners |

## Types

- Strict JSON: no comments, no trailing commas, no duplicate keys.
- Switches are `true`/`false`; counts, ports and seconds are numbers (`3000`,
  not `"3000"`); sizes are strings with a unit (`"512m"`, `"8GB"`); lists are
  arrays of strings. No line breaks inside strings.
- A backslash in a regex is doubled: `"127\\.0\\.0\\.1"`.
- An unknown key is an error that suggests the nearest real one.

## Common edits

- **Turn on the CI gate**: `"ci": { "required": true, "check": "<exact check name>" }`
  and `"source": { "githubRepo": "owner/name" }`. The check name is the job or
  check-run name GitHub shows on the commit.
- **A slow-starting app fails health**: raise `deploy.readySeconds`.
- **Soak too strict or too short**: `deploy.soakSeconds`, `deploy.soakMax5xx`.
- **A smoke test**: `deploy.smoke` is a shell command; `$HB_SMOKE_URL` and
  `$HB_SMOKE_HOST` point at the gateway.
- **More memory or CPU**: `resources.memory`, `resources.cpus`. During a deploy
  two copies run, so Docker's VM needs room for both (`hb doctor` checks).
- **Webhooks**: `gateway.webhooks.paths` gets a stricter rate class.
- **Required environment variables**: `envPolicy.require`; the values go in
  the secrets file (`paths.envFile`), never in the manifest.
- **Runners**: `"runners": { "enabled": true }`, and the workflow's `runs-on`
  includes `hb-<app>` (see `docs/runners.md`).

## After editing

1. `hb config --check`: lists every problem at once; must report valid.
2. `hb config --get <key>` shows the resolved value (`hb config --get app.port`).
3. For gateway, ports, resources or Redis: `hb render --check` validates the
   rendered nginx and compose config with the real tools. The change reaches
   production with the next deploy.
4. Commit `heisenberg.json` with the app's code.

An `HB_*` variable exported in a shell overrides the manifest for that one
command (`HB_SOAK_SECONDS=10 hb deploy`), but the background agents (launchd or systemd) never see it:
anything that must hold for auto-deploy belongs in the manifest.
