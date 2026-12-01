# The manifest: heisenberg.json

`heisenberg.json` describes how Heisenberg hosts one app. It lives in the app's
repository, is safe to commit, and is the only configuration file you write.
Secrets never go in it: they live in `~/.heisenberg/<app>/app.env` (mode 600).

`hb init` writes a starting manifest. The reference for every key, with its
type, default and meaning, is the schema,
[schema/heisenberg.schema.json](../schema/heisenberg.schema.json). Editors that
understand JSON Schema (VS Code, JetBrains, Zed, Neovim with a JSON language
server) read it through the `$schema` line, so you get completion and a
description of each key as you type.

## A complete example

```json
{
  "$schema": "https://raw.githubusercontent.com/GitCoder052023/Heisenberg/main/schema/heisenberg.schema.json",
  "name": "shop",
  "domain": "api.shop.example",

  "app": {
    "port": 3000,
    "healthPath": "/health",
    "readyPath": "/ready",
    "readyMatch": "\"status\":\"ready\"",
    "command": "node server.js"
  },
  "source": { "git": "https://github.com/acme/shop.git", "branch": "main" },
  "resources": { "cpus": 2, "memory": "1g" },
  "redis": { "enabled": true },

  "gateway": {
    "blockedPrefixes": ["/admin", "/internal"],
    "securityContact": "security@shop.example",
    "webhooks": { "paths": ["/webhooks/stripe"], "rate": "10r/s" }
  },

  "ci": { "required": true, "check": "Deploy gate" },
  "deploy": {
    "smoke": "curl -fsS -H \"Host: $HB_SMOKE_HOST\" \"$HB_SMOKE_URL/health\"",
    "soakSeconds": 120
  },
  "incidents": { "github": true },

  "envPolicy": {
    "require": ["NODE_ENV", "DATABASE_URL", "SESSION_SECRET"],
    "forbid": { "NODE_ENV": ["development", "test"] },
    "forbidMatch": { "DATABASE_URL": "(localhost|127\\.0\\.0\\.1|host\\.docker\\.internal)" },
    "minLength": { "SESSION_SECRET": 32 }
  }
}
```

Only `name` and `domain` are required. Anything left out takes its default, so
a manifest holds only what is particular to your app.

## The sections

| Section | What it covers |
| --- | --- |
| `name`, `domain` | The app's slug and the public hostname the tunnel serves |
| `app` | The container contract: port, health and readiness routes, command, user, read-only root, crash pattern, metrics path |
| `source` | The repository and branch production deploys from, and its GitHub `owner/name` |
| `build` | Dockerfile, build context, image name, how many images to keep, reusing CI's tested image |
| `resources` | CPU and memory ceilings, the governor's floor and host reserve, process and tmpfs limits |
| `ports` | Every port published on 127.0.0.1: gateway, admin, tunnel metrics, and the monitoring stack's |
| `network` | The compose subnet the gateway trusts for real client IPs |
| `gateway` | Rate limits, body size, allowed methods, blocked prefixes, security headers, webhook rate class |
| `redis` | The optional private Redis |
| `ci` | The CI gate |
| `deploy` | The release gates: readiness, warm-up, smoke command, soak |
| `incidents` | Filing failed releases as GitHub issues |
| `autoDeploy` | The watcher's poll interval and settle time |
| `envPolicy` | Rules for the secrets file (below) |
| `observability` | The monitoring stack (`hb obs`) |
| `edge` | The optional Cloudflare Worker (`hb edge`) |
| `runners` | On-demand self-hosted CI runners (`hb runners`) |
| `paths`, `stack`, `tunnel`, `agents`, `bin`, `doctor` | Where things live on this machine and what they are called. The defaults suit almost everyone |

## Types

The manifest is checked against the schema before any command runs, and every
problem is listed at once:

```
error: /Users/you/shop/heisenberg.json is not a valid manifest
    - app.prot: not a setting (did you mean "app.port"?)
    - redis.enabled: must be true or false, not a string
    - gateway.blockedPrefixes: item 1 ("/a /b") may not contain spaces
```

- Switches are `true` / `false`.
- Lists are JSON arrays of strings: `["GET", "POST"]`.
- Counts, ports and seconds are numbers, not strings: `3000`, not `"3000"`.
- Sizes keep their unit and are strings: `"512m"`, `"8GB"`.
- Strings may not contain line breaks.
- The file is strict JSON: no comments and no trailing commas. A syntax error
  gives its line and column, and a key written twice is an error rather than
  the last one silently winning.

After the types, the values themselves are checked (a port between 1 and
65535, a hostname that is a hostname, a CPU floor below the ceiling...). Those
problems name the manifest key too:

```
error: the configuration is not valid (/Users/you/shop/heisenberg.json)
    - app.port='70000': must be a port number between 1 and 65535
```

`hb config --check` runs both checks without doing anything else.

## The env policy

`envPolicy` holds rules for the secrets file. `hb deploy` checks them on the
host before anything starts, and when `app.command` is set a small guard checks
them again inside the container at every start, so production can never boot
with development settings even if someone starts the container by hand.
Problems name variables, never their values.

| Rule | Form | Means |
| --- | --- | --- |
| `require` | `["NAME", ...]` | set and not empty |
| `forbid` | `{"NAME": "value"}` or `{"NAME": ["v1", "v2"]}` | never equal to these |
| `requireMatch` | `{"NAME": "ERE"}` (or a list) | matches every extended regex |
| `forbidMatch` | `{"NAME": "ERE"}` (or a list) | matches none of them |
| `minLength` | `{"NAME": 32}` | at least this many characters |

Remember that a backslash in a JSON string is written twice: the regex
`127\.0\.0\.1` is `"127\\.0\\.0\\.1"` in the manifest.

`hb policy` checks the secrets file against the rules on its own.

## Overriding a setting for one run

Every key has an environment variable, named in the schema as `x-hb-env`
(`app.port` is `HB_APP_PORT`, `deploy.soakSeconds` is `HB_SOAK_SECONDS`).
Exported, it wins over the manifest for that command:

```bash
HB_SOAK_SECONDS=10 hb deploy
```

The background agents (launchd on macOS, systemd on Linux) do not see your shell's environment, so anything that must
hold for auto-deploy belongs in the manifest.

`hb config` prints every setting as it is in effect, by variable name.
`hb config --get` prints one, by either name:

```bash
hb config --get app.port
hb config --get HB_APP_PORT
```

## Several apps, or a manifest elsewhere

Commands read `./heisenberg.json`. Point them at another file with
`hb --config path/to/file.json <command>` or by exporting `HB_CONFIG`. Each app
on the same Mac needs its own `name`, its own `network.subnet` and its own
`ports`.

## Coming from Heisenberg 0.1

0.1 read `heisenberg.env`, shell assignments such as `HB_APP_PORT=3000`, and an
optional `~/.heisenberg/<app>/policy.env`. Convert both with:

```bash
hb config --migrate            # ./heisenberg.env -> ./heisenberg.json
```

It writes `heisenberg.json` beside the old file, folds the policy file in as
`envPolicy`, lists any variable that is not a setting, and checks the result.
It never deletes or changes the old files. When the result looks right, delete
them and run `hb agents install` again so the watcher reads the new file.

## How it is read

There is nothing to install: hb reads the manifest with the JavaScript engine
built into macOS (`osascript -l JavaScript`), through
[lib/manifest.js](../lib/manifest.js). The schema maps each key to the
variable the shell modules use, so the rest of Heisenberg works on plain
settings, and the same checks apply whether a value came from the manifest or
from the environment.
