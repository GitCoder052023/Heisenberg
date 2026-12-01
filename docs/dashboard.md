# The dashboard: hb dash

`hb dash` is a web dashboard for the machine that runs your backend: every commit
on the deploy branch from push to live, the CI that gates it, every deploy's
stages, production's state, the CI runners, and buttons for what `hb` already
does. It runs on this machine only and is never exposed to the internet.

```bash
hb dash            # start it (Ctrl-C stops it)
hb dash login      # in another terminal: opens it in your browser, signed in
```

It opens at **http://hb.localhost:8092** (`ports.dashboard` in the manifest).
To keep it running in the background, install its launchd agent:

```bash
hb agents install dash
hb dash login
```

It needs Node 22.18 or later (`brew install node`). There is nothing to
install with npm: the server runs on Node's own TypeScript support, and the UI
ships already built.

## What it shows

| Page | What you see |
| --- | --- |
| **Deployments** | The newest commits on `source.branch`, each with a status: CI running, passed or failed; deploying; live; superseded by a newer release; failed at a gate; rolled back. |
| **Deployment** | One commit: its workflow runs and jobs with their steps, the failing tests, type errors and lint errors pulled to the top of each failed job, the full job log (live from the runner while GitHub has none yet), every deploy of it stage by stage (CI gate, health, warm-up, cutover, smoke, soak...), and its incident reports. Deploy it, or roll back to it while its image is still on disk. |
| **Production** | What is live and in which colour, the previous and last good releases, failed releases, incident reports (and whether they reached GitHub), the containers, the images a rollback can use, readiness and the public health route, auto-deploy, planned downtime. |
| **CI runners** | With `runners.enabled`: each runner as GitHub and this machine see it, the job it is running, the runs queued for them (stale ones flagged), the host guard's conditions. Start, stop, re-run failed jobs, cancel a run. |
| **Activity** | Everything started from the dashboard, or by an AI agent through [hb mcp](agents.md), with its full timestamped output, live while it runs. |

Statuses are read from what `hb` already writes (the state directory, the
watcher's log at `~/Library/Logs/heisenberg/<app>/watch.log`) and from GitHub.
The dashboard decides nothing about deploys itself.

Deploys run by the watcher are read from its log. Deploys started from the
dashboard or by an agent are kept as actions. A deploy run by hand in a
terminal leaves no record of its output, and its page says so.

## What it can do

Every button runs an `hb` command (or `gh`, for CI) against the same manifest,
with its arguments checked first. The full list is `ACTIONS` in
[lib/node/actions.ts](../lib/node/actions.ts).

| Button | Runs | You confirm by |
| --- | --- | --- |
| Deploy a commit | `hb deploy <sha> [--force]` | typing its short SHA |
| Roll back | `hb rollback [<tag>]` | typing the target |
| Pause / resume auto-deploy | `hb watch pause` / `hb watch resume` | resume needs no confirmation |
| Take offline / bring back | `hb pause` / `hb resume` | typing the app's name to go offline |
| Runners | `hb runners up` / `down` / `status` | start and stop |
| Re-run failed jobs, cancel a run | `gh run rerun <id> --failed`, `gh run cancel <id>` | yes |
| Verify, status, doctor | `hb verify [--local]`, `hb status --public`, `hb doctor` | no |

What it deliberately cannot do:

- **Skip the CI gate.** No request can produce `hb deploy --skip-ci-gate`, and
  a test guards this. Waiving CI is a decision for a person at a terminal.
- **Change a state file or start and stop a colour by hand.** That is what
  `hb deploy` and `hb rollback` are for.
- **Run two actions that hold the host at once.** Deploy, rollback, going
  offline or online, and starting or stopping runners take turns.
- **Interrupt a deploy or a rollback.** Stopping one part-way could leave
  production between colours. Read-only actions (verify, status, doctor) can
  be interrupted.

**Stopping the dashboard does not stop what it started.** Each action runs in
a detached process that writes its output to `<paths.root>/actions/` and
finishes on its own, as it would in a terminal.

## Security

The dashboard can deploy and roll back production, so it is locked down:

- It listens on **127.0.0.1 only**; nothing on your network can reach it.
- It answers only requests whose `Host` names it (`hb.localhost`,
  `127.0.0.1` or `localhost` on its port), which defeats DNS rebinding.
- It refuses cross-site browser requests (`Sec-Fetch-Site`) and foreign
  `Origin`s, so a page you have open elsewhere cannot drive it.
- Every API request needs the **token** or a **session**. The token is created
  on first use in `~/.heisenberg/<app>/dash.env`, mode 600; the dashboard
  refuses a token file other users can read or one inside a repository.
- `hb dash login` trades the token for a one-time code (valid once, for two
  minutes), which the browser trades for an `HttpOnly`, `SameSite=Strict`
  session cookie that lasts 14 days. You can also paste the token on the
  sign-in page. Sessions are stored as hashes.
- The cookie is set on `hb.localhost`, a host name no other app uses (cookies
  ignore ports, and plain `localhost` is shared with every dev server), and is
  named after the app, so two apps' dashboards do not sign each other out.
- Changes must be `application/json`, which a browser cannot send
  cross-origin without a preflight the server never answers.
- Pages are served with a strict Content-Security-Policy, `X-Frame-Options:
  DENY` and `Referrer-Policy: no-referrer`.

GitHub access borrows this machine's `gh` login (`gh auth token`, kept in memory
only): the dashboard can see and do what `gh` can.

## Several apps on one Mac

Each app has its own dashboard on its own port: give each manifest a
different `ports.dashboard`, and open each at `http://hb.localhost:<port>`.

## Developing the UI

The UI is React, Vite and Tailwind, in `dashboard/src`; its build in
`dashboard/dist` is committed, and CI checks that the commit matches the
source.

```bash
cd dashboard
npm ci
npm run dev        # http://hb.localhost:5173, proxying /api to the running hb dash
npm run typecheck  # the UI, the server, lib/node and their tests
npm run build      # then commit dashboard/dist with the source
```

Run the server with `HB_DASH_DEV_PORT=5173 hb dash` so it accepts the dev
server's origin. The dev server adds no credentials; you sign in the same way.
