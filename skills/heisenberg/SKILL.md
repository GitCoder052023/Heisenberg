---
name: heisenberg
description: Operate, deploy, debug or configure a backend self-hosted on a Mac with Heisenberg (the `hb` CLI). Use when the task involves hb or heisenberg.json - shipping or rolling back a release, a deploy that failed a gate (CI, health, smoke, soak), production being down or unhealthy, CI runs stuck or queued on hb's self-hosted runners, planned downtime, incident reports, reading app or gateway logs, editing or validating heisenberg.json, or migrating from heisenberg.env.
---

# Heisenberg (hb)

Heisenberg runs one app's Dockerised backend on a Mac behind a Cloudflare
Tunnel, with blue/green deploys that are gated on CI and roll themselves back.
`hb` is its CLI; `heisenberg` is the same command. You can operate it through
the **heisenberg MCP tools** (`hb_*`) when they are connected, or through the
CLI. Prefer the MCP tools: they return structured data and record every change
in the Activity log the person sees in the dashboard.

## Mental model

- **The manifest**, `heisenberg.json`, in the app's repository: name, domain,
  app contract (port, `/health`, `/ready`), source repo and branch, CI gate,
  deploy gates, runners. Safe to commit. Settings resolve as environment
  (`HB_*`) > manifest > defaults. Secrets are NOT in it: they live in
  `~/.heisenberg/<app>/app.env` (mode 600), checked against `envPolicy`.
- **Two colours.** The app runs as `blue` or `green` in compose project
  `hb-<app>`; nginx (the only published port, on 127.0.0.1) points at the live
  one. A deploy starts the other colour beside it, proves it, then cuts over.
  The old colour keeps running until the new one survives its soak.
- **The gates**, in order: policy > CI (`ci.check` passed on this exact commit)
  > build (or reuse CI's image) > health > warm-up > cutover > smoke > soak.
  Before cutover a failure never touches production; after it, traffic moves
  back to the old copy automatically. Either way the release is **marked
  failed** and an **incident report** is written.
- **The state directory** (`paths.state`, default `~/.heisenberg/<app>/state`):
  what is live (`current-tag`, `active-color`, `last-good-tag`...), the deploy
  lock, `failed-releases/`, `incidents/`, `offline`, `autodeploy-paused`. Only
  hb writes it. Image tags are the commit's first 12 hex characters.
- **The watcher** (`hb watch`, a launchd agent) polls the branch, waits for
  CI, lets pushes settle and deploys the newest commit. It never retries a
  commit marked failed. `hb watch pause` stops auto-deploy only.
- **Runners** (optional): self-hosted GitHub Actions runners on the same Mac,
  started while GitHub has work queued and stopped when idle. Guards fail a job
  rather than run it when disk is low or production is unhealthy.
- **Actions.** The dashboard and the MCP tools change things only by running hb
  commands as detached *actions* (one record and log each, shared by both).
  They survive the server stopping. None of them can skip the CI gate.

## Reading the situation

Always look before you act. With MCP tools:

| Question | Tool |
| --- | --- |
| Anything wrong right now? | `hb_overview` (alerts, live tag, lock, running actions) |
| What is live, health, rollback targets, failed releases | `hb_production` |
| Which commits are where | `hb_deployments` (status per commit) |
| Why did this commit fail / can I ship it? | `hb_deployment {sha}` |
| Why did a CI job fail? | `hb_job_log {jobId}` (failures + tail) |
| What did the failed deploy report? | `hb_incident` (list), `hb_incident {file}` |
| App/gateway errors | `hb_logs {service: "app"}` / `"gateway"`, with `since` |
| CI stuck or queued | `hb_runners` |
| Settings and paths | `hb_config` |
| What is running / what ran | `hb_actions`, `hb_action {id}` |

Without MCP, the CLI equivalents: `hb status [--public]`, `hb logs app --tail
200 --since 10m`, `hb config`, `hb runners status`, `hb verify`, `hb doctor`,
and the incident files under `<state>/incidents/`. `gh run view` and
`gh run view --log-failed` cover CI. All of these are read-only.

## Playbooks

### Ship a commit
1. `hb_deployment {sha}`: CI must have passed for this exact commit (status
   `ci_passed`, or the check concluded `success`). If CI is running, wait; if it
   failed, see "CI failed" below. Do not deploy a red commit.
2. Check `hb_overview`: no deploy lock, nothing exclusive running, not offline.
3. Confirm with the person (unless they asked for this exact deploy).
4. `hb_deploy {sha}` (CLI: `hb deploy <sha>`). It waits up to `waitSeconds`
   (default 60); a deploy takes minutes, so follow with
   `hb_action {id, waitSeconds: 300}` until it ends.
5. Succeeded: confirm with `hb_production` and a look at `hb_logs app`.

### A deploy failed at a gate
1. Do **not** roll back on top of it: a failure after cutover already moved
   traffic back, and one before cutover never touched production.
   `hb_production` shows what is live.
2. `hb_deployment {sha}`: the failed gate, each stage's lines, the incident.
   `hb_incident {file}`: the report with the last logs.
3. By gate:
   - **policy**: the secrets file breaks `envPolicy`. The person must fix
     `app.env`; never print or guess secret values.
   - **CI**: the check failed or is pending (pending exits 3; the watcher
     retries). Read the failing job with `hb_job_log`.
   - **build**: Dockerfile or build context problem; reproduce locally.
   - **health / warm-up**: the app never answered 2xx on `app.readyPath` (or
     not matching `app.readyMatch`). Usually config, a missing env var, a
     database it cannot reach, or a slow start (`deploy.readySeconds`).
   - **cutover / smoke**: gateway config or the public health route; check
     `hb_logs gateway`.
   - **soak**: crash line (`app.crashPattern`), a restart, or too many 5xx after
     going live. The incident has the lines.
4. Fix forward: push a fix; CI runs; the watcher (or you) deploys the new commit.
5. The failed commit is marked failed. Redeploy it with `force` only once the
   cause is gone (an outside dependency recovered, say), never to retry blindly.

### CI failed
`hb_deployment {sha}` lists the jobs and extracted failures; `hb_job_log
{jobId}` gives the detail. A real failure needs a code fix. A flaky or
infrastructure failure (runner died, network): `hb_ci_rerun_failed {runId}`.

### Production is unhealthy now
1. `hb_overview` and `hb_production`: is Docker up, which tag is live, what do
   ready and public health say, is a deploy running (lock held)?
2. If a deploy is running, let it finish: it handles its own failure. Never
   interrupt a deploy or rollback.
3. If the live release went bad after its soak (it was fine, now errors):
   confirm with the person, then `hb_rollback` (previous release) or
   `hb_rollback {tag}` (any image still on disk; `hb_production` lists them).
   Rollback is the first thing to reach for; it takes seconds.
4. Consider `hb_autodeploy {state: "pause"}` so a new push does not land
   mid-incident, and tell the person you did.
5. Docker not answering: the person restarts Docker Desktop (`open -a Docker`;
   `killall com.docker.backend` if it hangs). Containers return by restart policy.
6. 1033/530 from Cloudflare means the tunnel is down (Mac asleep, agent not
   loaded): `hb agents status`, `hb tunnel status`.
7. Then find the cause in `hb_logs app` / `hb_logs gateway` and fix forward.

### CI stuck or queued
1. `hb_runners`: are runners online? Is a guard refusing (low disk, production
   unhealthy)? How long has each run waited, is it stale?
2. A guard refusing is the system working: fix the disk or production first.
3. Runs queued and no runner online: `hb_runners_up`. A superseded run hogging
   the runners: `hb_ci_cancel {runId}`. Never leave runners up by hand longer
   than needed; the watcher's autoscale stops them when idle.

### Planned downtime
Only when the person asks: `hb_offline` (`hb pause`) stops the tunnel and
auto-deploy; with the edge Worker visitors get a 503 and the uptime check stays
quiet. `hb_online` (`hb resume`) brings it back. Say clearly that the site is
down until then.

### Change a setting
1. Find the key in `schema/heisenberg.schema.json` (each has a description,
   default and `x-hb-env` variable), or see `references/manifest.md`.
2. Edit `heisenberg.json`: strict JSON, numbers as numbers, sizes as strings
   (`"512m"`), lists as arrays.
3. `hb config --check` must say the configuration is valid.
4. Settings used by the launchd agents take effect on their next run; a change
   to the stack (ports, resources, gateway) takes effect on the next deploy.
   `hb render --check` validates the rendered nginx and compose config.
5. Commit the manifest with the app. Never put secrets in it.

### Migrate from heisenberg.env (Heisenberg 0.1)
`hb config --migrate` writes `heisenberg.json` beside `heisenberg.env`, folding
in `policy.env` as `envPolicy`. Review it, `hb config --check`, then the person
deletes the old files and runs `hb agents install` so the watcher reads the new
file. It never changes or deletes the old files itself.

## Safety rules (never break these)

1. **Never skip the CI gate** (`hb deploy --skip-ci-gate`) unless the person
   explicitly tells you to, for this commit. The MCP tools cannot do it at all;
   it is a person's decision at a terminal.
2. **Never edit files in the state directory**, never start, stop or retarget
   the `blue`/`green` containers or nginx by hand, and never `docker compose`
   the `hb-<app>` project directly. Change production only through hb.
3. **Never put secrets in heisenberg.json**, and never print the secrets file.
   Report variable names, not values.
4. **Never interrupt a deploy or rollback.** Stopping one part-way could leave
   production between colours. Wait for it.
5. **Confirm before** `hb_deploy`, `hb_rollback`, `hb_offline` and
   `hb_runners_down`, unless the person asked for exactly that action.
6. **Do not "fix" a rollback** by redeploying the commit it left. Fix forward,
   or `force` once the cause is gone.
7. **Never force a commit marked failed** to make a problem go away; find why
   it failed first.
8. Do not run `hb agents`, `hb tunnel setup`, `hb firewall`, `hb harden
   --apply` or `hb init --force` unless asked: they change the machine itself.

## Command reference

Read-only: `hb status [--public]`, `hb logs [app|gateway|redis|all] [--since
10m] [--tail N]`, `hb config [--check|--get KEY|--json]`, `hb verify
[--local]`, `hb doctor`, `hb policy`, `hb runners status`, `hb render --check`,
`hb agents status`, `hb tunnel status`, `hb version`.

Changes production: `hb deploy [REF] [--force]` (exit 3 = CI still pending),
`hb rollback [TAG]`, `hb pause` / `hb resume`, `hb watch pause|resume`,
`hb runners up|down`.

Every command takes `--config FILE` before it (default: `$HB_CONFIG`, then
`./heisenberg.json`). `hb help <command>` explains any of them.

More: `references/tools.md` (every MCP tool and its CLI equivalent),
`references/manifest.md` (the manifest's sections and common edits).
