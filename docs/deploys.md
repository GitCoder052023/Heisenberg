# Deploys

`hb deploy [REF]` ships a commit (default: the tip of `source.branch`). The new
release runs beside the old one and must pass every gate before, and after, it
gets traffic.

## The gates

| Gate | Passes when | On failure |
| --- | --- | --- |
| **policy** | the secrets file passes its env policy | nothing started |
| **CI** (`ci.required`) | the `ci.check` check passed on this exact commit. Pending exits with status 3 and the watcher retries; an unreachable GitHub is never a pass | release marked failed, incident filed |
| **build** | the image builds, or CI's image for this commit is already on the Mac (its commit label proves it) and is reused | marked failed, incident |
| **health** | the new copy answers 2xx on `app.readyPath` (and matches `app.readyMatch`) within `deploy.readySeconds` seconds, asked directly inside the compose network | candidate stopped; production never touched |
| **warm-up** | it answers ready `deploy.warmupProbes` times in a row | same |
| **cutover** | nginx accepts the new config and fresh requests are confirmed to reach the new copy | stays on the old copy |
| **smoke** | the public health route through the gateway, then `deploy.smoke` | traffic moves back to the old copy, still running |
| **soak** | for `deploy.soakSeconds`: still ready, smoke probes pass, no restart, no line matching `app.crashPattern`, at most `deploy.soakMax5xx` 5xx responses | moves back |

Then the old copy is stopped, `last-good` is recorded, and old images are
pruned (the live, previous and last-good ones are always kept).

A failed release is marked in `state/failed-releases/` so the watcher does not
retry it every poll. Retry it on purpose with `hb deploy <tag> --force`, or push
a fix.

## Why each gate exists

- **The cutover wait.** `nginx -s reload` returns before old workers stop
  routing, so a smoke test fired immediately can reach the old release and pass
  it. The deploy waits until the admin port reports the new upstream.
- **The soak's synthetic traffic.** "No errors in 60 seconds" over an idle
  service at 3am is a sleep that always passes. Smoke probes spread across the
  window give the error checks something to judge.
- **Never backwards.** A commit the live release already contains is not
  deployed over it (a slower pipeline finishing after a newer one).
- **Image provenance.** A tag is a name anyone can apply; the commit label on
  the image is what proves which source it came from.

## Rollback

`hb rollback` starts the previous image (or `hb rollback <tag>`, any image still
on disk), checks it answers ready, moves the gateway onto it and stops the
other copy. No rebuild; seconds. The release you left is marked failed so the
watcher does not put it straight back.

## Auto-deploy

`hb agents install watch` runs `hb watch` every `autoDeploy.intervalSeconds` seconds:

1. files any incident report still waiting for GitHub;
2. checks the live release's first 15 minutes for crash lines and 5xx. Past
   the soak it has served real traffic, so trouble is reported, not rolled
   back automatically;
3. fetches; if the branch moved and the commit is not failed: waits for CI,
   lets pushes settle for `autoDeploy.settleSeconds`, and deploys the newest commit.

A fetch that keeps failing for 30 minutes, or CI that never finishes within
`ci.maxWaitMinutes`, is reported once. `hb watch pause` stops auto-deploy
until `hb watch resume`; deploying by hand still works.

## Incidents

Every failure writes `state/incidents/<time>-<stage>-<tag>.md`: what failed,
whether production was touched, what it rolled back to, and the last 150 log
lines with anything that looks like a secret masked. With `incidents.github`
it is also opened as a GitHub issue, or queued and sent on a later poll if
GitHub is unreachable.
