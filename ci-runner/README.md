# CI runners on demand (optional module)

GitHub Actions self-hosted runners on the machine that serves production (a Mac
or a Linux server), for the app's own repository (`source.githubRepo`). They
exist only while GitHub has a run queued or in progress, so CI costs nothing,
builds on the same machine -- and architecture, arm64 or x64 -- that builds the
production image, and never runs unattended.

Off by default. Turn it on in `heisenberg.json`:

```json
"runners": {
  "enabled": true,
  "count": 2,
  "macos": { "enabled": false }
}
```

`count` is how many Linux runners take jobs side by side; `macos.enabled` adds
a native macOS runner (install it once with `hb runners macos install`). The
native runner is macOS only: on Linux `hb config --check` refuses
`macos.enabled`, and `hb runners macos ...` says so.

and send jobs to them:

```yaml
jobs:
  test:
    runs-on: [self-hosted, linux, arm64, hb-<app>]     # runners.labels; x64 on an x86_64 machine
```

`gh` must be signed in (`gh auth login`) as an admin of the repository: it mints
the registration tokens and reads the queue.

## Commands

```bash
hb runners status      # containers, how GitHub sees them, host disk
hb runners up          # register and start the Linux runners now
hb runners down        # stop them all; drop registrations GitHub lists as offline
hb runners autoscale   # one scaling decision (hb watch makes it every poll)
hb runners logs [N]    # follow Linux runner N
hb runners build       # rebuild the runner image
hb runners macos install | uninstall | status
```

## On demand, never left running

`hb watch` (the launchd agent on macOS, the systemd user unit on Linux, every
`autoDeploy.intervalSeconds`) calls `autoscale` first, also while auto-deploy is
paused or the backend is offline:

| GitHub says | autoscale does |
| --- | --- |
| a run is queued or in progress, fewer than `runners.count` up | starts the missing runners (and the macOS runner) |
| nothing queued or running, runners up | marks them idle; after `runners.idleMinutes` still idle, and none of ours mid-job, stops them all |
| nothing answers | changes nothing |
| (`runners.enabled` false) | stops any runner still up |

Queued runs are counted from the newest runs, unfiltered: GitHub's own
`?status=queued` filter has been seen to lag, answering 0 for a run the same API
listed as queued a second later. A runner GitHub reports as busy is never
stopped, and when GitHub cannot say, it counts as busy.

Two runs at once share the runners rather than one stopping them under the
other. Containers start with `--restart no`: one that came back on its own after
a reboot would only try to re-register with an expired token.

## What keeps CI off production's toes

**Caps.** Each Linux runner is capped at `runners.memory` (swap pinned to the
same value, so a job that wants more is killed instead of swapping the machine
to a halt) and `runners.cpus`. Size them so `COUNT x MEMORY` plus twice
`resources.memory` (a deploy runs two copies) fits in Docker's VM (on Docker
Engine, in the machine's memory). Containers a job
boots through the socket run beside the runner and need caps of their own.

**Guards a workflow cannot skip.** The checks are runner hooks
(`ACTIONS_RUNNER_HOOK_JOB_STARTED` / `_COMPLETED`, baked into the image and
root-owned), not workflow steps: editing a workflow cannot drop them, and a
cancelled job still gets its cleanup.

### Before a job: `hooks/job-started.sh`

| Condition | What happens | Why |
| --- | --- | --- |
| `$HB_STATE` not a mount, in a container | refused | Without the bind mount, `df` would measure the container's own overlay: plenty of room while the host is full. Read from `/proc/self/mountinfo` (or `mountpoint`); `hb runners up` sets `HB_GUARD_REQUIRE_MOUNT=1`, the native macOS runner `0` |
| Under `runners.minFreeGb` free | refused | A build that fills the disk takes production with it. `df` runs on the read-only bind mount of `$HB_STATE`, so it measures the host, not the container |
| `$HB_STATE/deploy.lock` held | **waits** up to `runners.lockWaitSeconds`, then refused with the holder's pid | A deploy competes for the same daemon and disk, and usually finishes in minutes. Refusing at once failed the second of two concurrent releases for no reason of its own |
| Production not ready across 4 probes, 10 s apart | refused | Adding a build to an unwell host is the wrong move, and a red CI run would bury the real problem. One missed probe (a cutover, a busy second) is not "unwell" |
| Docker not answering | refused | Nothing downstream would work |

**A refusal fails the job**, deliberately. Deploys are gated on CI, so "the host
was not safe to test on" must never read as "the tests passed"; a skipped or
neutral job would. The reason is printed as an `::error::` annotation on the
job's page.

### After a job: `hooks/job-completed.sh`

Removes what this runner's job left behind, and nothing else:

* **Found by owner, never by name.** The runner exports two markers. Label every
  container and network a job starts with both:

  ```bash
  docker run     --label "$HB_JOB_LABEL" --label "$HB_JOB_OWNER_LABEL" ...
  docker network create --label "$HB_JOB_LABEL" --label "$HB_JOB_OWNER_LABEL" ...
  ```

  `HB_JOB_LABEL` is `<build.labelPrefix>.ci-job=true`; `HB_JOB_OWNER_LABEL` names
  this runner, so one runner never removes the job running on the next.
* **Both markers, on the container itself.** A marker inherited from the image
  does not count. **Never label an image with them**: containers inherit image
  labels, so every container started from that image -- production's included
  -- would carry them. That is how a reaper once deleted a live API.
* **Never a compose project's**, whatever its labels say. Production and the
  observability stack are compose projects.
* **Never broad prunes.** `docker system prune` would take networks and volumes
  production depends on. Only dangling images are pruned; the app's tagged
  images (`build.image`, which CI builds here so a deploy can ship the tested
  artifact) are bounded to the newest `build.keep`, and the live, previous,
  last-good and colour tags in `$HB_STATE` are never taken. Tags `ci` / `ci-*`
  are left to the workflow that made them: another runner's job may be using it.
* The build cache is pruned down to `runners.buildCache`.

The native macOS runner removes no containers unless told to
(`HB_GUARD_REAP=1`): the platform sets the default, so a stale per-runner
setting cannot turn it on.

## The registration token

`hb runners up` mints one registration token through `gh api` just before
starting the runners (it lasts an hour and serves all of them). It is passed to
each container as `RUNNER_TOKEN`, used once by the entrypoint to register, and
then unset, so neither the runner nor any job inherits it. hb never writes it to
a file. It does remain in the container's configuration (`docker inspect`) until
the container is removed, readable to anyone with access to the Docker socket --
who can already do anything on this machine -- and expires within the hour.

The runner keeps its own credentials (`.runner`, `.credentials`) inside the
container, as any self-hosted runner does. `hb runners down` removes the
containers, and with them those files.

## What this does not protect against

A job has the host's Docker socket. A workflow that wanted to could stop
production's containers, and nothing here prevents it. The control is who can
change workflows: use these runners only for a **private** repository whose
workflows are reviewed, never for one that runs pull requests from forks. Treat
a change to a workflow that runs here as a change to production tooling.

## The native macOS runner

For jobs that need macOS itself. It runs natively, so it has no caps; the same
guard hooks protect the host (pointed at host paths, Docker optional).
`hb runners macos install` downloads GitHub's runner release, verifies it
against `runners.sha256Macos`, registers it as `<runners.name>-native`
and installs its launchd service **stopped**. Autoscale then starts and stops it
with the Linux runners; its `.env` (the hooks' settings) is rewritten on every
start, because a copy written once at install once kept an old runner on
settings that had since changed. If launchd starts it at login, autoscale stops
it again once idle.

## On Linux

The Linux runners work the same on a Linux host, with Docker Engine or Docker
Desktop for Linux:

* The image is built for the daemon's architecture: arm64 checks against
  `runners.sha256Linux`, x64 against `runners.sha256LinuxX64`.
* The socket mounted into each runner is `/var/run/docker.sock`, the daemon's
  own path on Docker Engine and Docker Desktop alike.
* Runners reach production's readiness as `host.docker.internal`, which
  `--add-host host.docker.internal:host-gateway` defines on Docker Engine.
  Engine maps that name to the host's bridge address, not its loopback, so a
  port published on `127.0.0.1` only is not reachable through it; see
  `docs/linux.md` for what the guard needs there.

## Troubleshooting

**"A session for this runner already exists."** A container was replaced
without a clean stop. `hb runners down` deletes the offline registration; then
`hb runners up`.

**Jobs fail in seconds with `Access to the path '/home/runner/_work/_tool' is
denied`.** The entrypoint chowns the work volume before starting the runner; if
it did not, it exited early: `hb runners logs`.

**Jobs queue forever.** Check the watch agent is running (`hb agents status`)
and its log shows `runners:` lines; then `hb runners status` for a runner that is
offline or whose labels do not match the workflow's `runs-on`.

**A guard hook change has no effect.** It does: `hb runners up` rebuilds the
image whenever anything in this directory is newer than the image, because
running a stale copy of the guards quietly is the one thing it must not do.

## Files

| Path | What |
| --- | --- |
| `Dockerfile` | The Linux runner (arm64 or x64): GitHub's release, checksum-pinned, plus the Docker CLI and gh |
| `entrypoint.sh` | Registers on start, unregisters on stop, drops the token, fixes socket and volume ownership |
| `hooks/job-started.sh` | The guards; fail the job when the host is not safe |
| `hooks/job-completed.sh` | The cleanup; two markers, no compose projects, bounded images and cache |
| `../lib/runners.sh` | Image, start/stop, GitHub queries, autoscale |
| `../lib/commands/runners.sh` | `hb runners` |
