# The heisenberg MCP tools

`hb mcp` serves these over stdio (register it with `hb mcp config`). Every
tool returns a short text summary plus `structuredContent`. Argument mistakes
and problems (a bad SHA, a manifest that does not load, another deploy
running) come back as a result with `isError: true` and a message saying what
to do.

## Read

| Tool | Arguments | Returns | CLI equivalent |
| --- | --- | --- | --- |
| `hb_overview` | - | live tag and colour, auto-deploy paused, offline, deploy lock, running actions, alerts | `hb status` |
| `hb_production` | - | live/previous/last-good tags, colour tags, health (ready and public), containers, images on disk, failed releases, incidents, watcher | `hb status --public` |
| `hb_deployments` | `limit?` (20), `status?` | recent commits with status and reason | `git log` + `gh run list` |
| `hb_deployment` | `sha`, `runId?`, `attempt?` | runs, jobs with extracted failures, deploy attempts with gate stages, incidents, image on disk | `gh run view` |
| `hb_job_log` | `jobId`, `tail?` (200), `failuresOnly?` | extracted failures and the log's tail; says what was left out | `gh run view --log-failed` |
| `hb_runners` | - | runners, queued runs and their age, guards, alerts | `hb runners status` |
| `hb_config` | - | resolved settings, manifest path, state/log/checkout paths | `hb config` |
| `hb_incident` | `file?`, `limit?` | list of reports, or one report | `<state>/incidents/*.md` |
| `hb_actions` | `limit?` (20) | recent actions (dashboard and agents) | the dashboard's Activity page |
| `hb_action` | `id`, `waitSeconds?` (0), `tail?` (80) | one action and its output; can wait for it to end | - |
| `hb_logs` | `service` (app, gateway, redis), `tail?` (200), `since?` | log lines | `hb logs <service> --tail N --since S` |

## Change (each one starts an action)

Each waits up to `waitSeconds` (default 60, at most 900, 0 returns at once),
then returns the action record, its last 80 output lines and the next step. If
it is still running, follow it with `hb_action {id, waitSeconds}`. The action
keeps running if the MCP server or the client stops.

| Tool | Arguments | Runs | Notes |
| --- | --- | --- | --- |
| `hb_deploy` | `sha`, `force?` | `hb deploy <sha> [--force]` | never skips the CI gate; exclusive |
| `hb_rollback` | `tag?` (12 hex) | `hb rollback [tag]` | exclusive |
| `hb_autodeploy` | `state`: pause or resume | `hb watch pause` / `resume` | |
| `hb_offline` | - | `hb pause` | site down until `hb_online`; exclusive |
| `hb_online` | - | `hb resume` | exclusive |
| `hb_runners_up` | - | `hb runners up` | exclusive |
| `hb_runners_down` | - | `hb runners down` | stops running jobs; exclusive |
| `hb_ci_rerun_failed` | `runId` | `gh run rerun <id> --failed` | |
| `hb_ci_cancel` | `runId` | `gh run cancel <id>` | |
| `hb_verify` | `local?` | `hb verify [--local]` | read-only |
| `hb_doctor` | - | `hb doctor` | read-only |
| `hb_status` | - | `hb status --public` | read-only |

"Exclusive" actions run one at a time: starting one while another is running
is refused with the name of the one running.

## Statuses

Deployment status (`hb_deployments`, `hb_deployment`): `queued`,
`ci_running`, `ci_passed`, `ci_failed`, `cancelled`, `deploying`, `live`,
`superseded` (was live, replaced by a newer release), `rolled_back`, `failed`
(a deploy gate failed; marked failed), `not_deployed`.

Action status: `running`, `succeeded`, `failed`, `interrupted`, `lost` (its
runner died without recording an exit, e.g. the Mac restarted: check
`hb_production` before doing anything else).

## Validation

- `sha`: 7 to 40 hex characters. `tag`: exactly 12 hex characters (the
  image tag, a commit's first 12 characters).
- `runId`, `jobId`: positive integers, from `hb_deployment` or `hb_runners`.
- `since`: `30s`, `10m`, `2h`, or an ISO time like `2026-01-31T12:00:00Z`.
- Unknown arguments are refused rather than ignored.
