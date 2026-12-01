# Quick start

From nothing to `https://api.example.com` served by your Mac. About 20 minutes,
most of it waiting for a first image build.

## 0. What you need

- A Mac (Apple Silicon) with [Docker Desktop](https://www.docker.com/products/docker-desktop/) running
- A domain whose DNS is on Cloudflare
- `brew install cloudflared gh node`
- Heisenberg installed (see the [README](../README.md#install))
- Your app in a git repository with a `Dockerfile`, meeting [the contract](../README.md#the-app-contract)

No app yet? Copy [examples/hello-node](../examples/hello-node) into a new
repository and push it somewhere this machine can clone from.

## 1. Describe the app

In the app's repository:

```bash
hb init
```

It asks for a name, the public hostname, the repository production deploys
from, the branch and the port, and writes:

- `heisenberg.json`: the manifest, everything about how the app is hosted.
  Commit it. [docs/manifest.md](manifest.md) explains every part.
- `~/.heisenberg/<app>/app.env`: the app's secrets, mode 600. Never commit it.

Put the app's environment variables in that secrets file:

```bash
$EDITOR ~/.heisenberg/<app>/app.env
```

Optionally add a policy to `heisenberg.json` so production can never start
with development settings:

```json
"envPolicy": {
  "require": ["NODE_ENV", "DATABASE_URL"],
  "forbid": { "NODE_ENV": "development" },
  "forbidMatch": { "DATABASE_URL": "(localhost|127\\.0\\.0\\.1)" },
  "minLength": { "SESSION_SECRET": 32 }
}
```

then check:

```bash
hb policy
```

## 2. Check the machine

On Linux, first follow [docs/linux.md](linux.md) to install Docker Engine,
Node and cloudflared and turn on lingering.


```bash
hb doctor
```

Fix anything marked `FAIL`. The usual ones:

- **Docker VM memory.** A deploy briefly runs two copies of your app, so
  Docker needs twice `resources.memory` plus some headroom: Docker Desktop >
  Settings > Resources.
- **Disk.** `docker system df` shows what can be reclaimed.
- **Port in use.** Change `ports.gateway` / `ports.admin`.

## 3. First deploy

```bash
hb deploy
```

It clones the repository into `~/.heisenberg/<app>/repo`, builds the image,
starts it, waits for `/ready`, starts the gateway, smoke-tests and soaks it.
Then:

```bash
hb status
curl -H "Host: api.example.com" http://127.0.0.1:8090/health
```

## 4. Put it on the internet

Once per Mac, sign in to Cloudflare (it opens a browser; pick your domain):

```bash
cloudflared tunnel login
```

Then:

```bash
hb tunnel setup     # creates the tunnel, writes its config, points DNS at it
hb agents install   # keeps the tunnel, auto-deploy and the governor running
hb verify           # the whole path, from the internet to the app
```

`https://api.example.com/health` now answers from your Mac.

## 5. Gate deploys on CI (recommended)

In `heisenberg.json`:

```json
"ci": {
  "required": true,
  "check": "test"
},
"incidents": {
  "github": true
}
```

`check` is the name of the GitHub check that must pass; `incidents.github`
files failed releases as GitHub issues.

and sign `gh` in: `gh auth login`. From now on a push to your branch is
deployed only after that check passes on the exact commit.

## Every day

| You want to | Run |
| --- | --- |
| ship | `git push` (the watcher deploys it), or `hb deploy` |
| undo the last release | `hb rollback` |
| see what is live | `hb status` |
| read logs | `hb logs app -f` |
| take it offline on purpose | `hb pause` / `hb resume` |
| stop auto-deploy for a while | `hb watch pause` / `hb watch resume` |
| check everything | `hb verify` |

Next: [how deploys work](deploys.md), [monitoring](observability.md),
[the edge Worker](edge.md), [free CI runners](runners.md).
