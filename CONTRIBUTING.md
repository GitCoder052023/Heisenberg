# Contributing to Heisenberg

Thanks for helping. Heisenberg is small on purpose, and every line in it is
there because something broke without it. Contributions that keep it that way
are very welcome.

## Before you start

- **Bugs:** open an issue with `hb version`, `hb doctor` output (redact
  anything private), what you ran and what happened.
- **Features:** open an issue first. A short discussion saves a long review.
- **Security issues:** never in public. See [SECURITY.md](SECURITY.md).

## Development setup

```bash
git clone https://github.com/GitCoder052023/Heisenberg.git
cd Heisenberg
tests/run.sh                 # offline suites, ~1 minute, no Docker needed
tests/linux/run.sh           # the same suites on Linux, in a Debian container
node --test tests/node/*.test.ts tests/*.test.mjs   # the Node core, dashboard and MCP servers
tests/e2e/run.sh             # real Docker end to end, ~5 minutes
```

Working on the dashboard's UI or type-checking the TypeScript:
`npm --prefix dashboard ci`, then `npm --prefix dashboard run typecheck` and
`npm --prefix dashboard run build` (commit `dashboard/dist` with the source).

The offline suites stub every external tool. The end-to-end suite builds and
deploys `examples/hello-node` in its own compose project, ports and subnet, and
removes everything it created when it finishes.

## How the code is laid out

| Path | What |
| --- | --- |
| `bin/hb` | Entry point. Resolves the install directory, loads `core`, `config`, `cli` |
| `lib/core.sh` | Output, the `hb_use` module loader, templates, small utilities |
| `schema/heisenberg.schema.json` | **The manifest's reference**: every key, its type, default and meaning, and the `HB_*` variable it sets |
| `lib/manifest.js` | Reads `heisenberg.json` against the schema (macOS's built-in JavaScript; node for its unit tests) |
| `lib/defaults.env` | Every setting's default, and why |
| `lib/config.sh` | Loading (env > heisenberg.json > defaults) and validation |
| `lib/cli.sh` | The dispatcher; commands are discovered from `lib/commands/` |
| `lib/commands/<name>.sh` | One file per command, with a header the dispatcher reads |
| `lib/*.sh` | One module per concern (`state`, `lock`, `compose`, `gateway`, `probe`, `gates`, ...) |
| `stack/`, `host/`, `edge/`, `observability/`, `ci-runner/` | Templates and assets |
| `lib/node/` | The TypeScript core the dashboard and the MCP server share: state, deploy logs, GitHub, runners, actions |
| `dashboard/` | `hb dash`: `server/` (Node, no framework) and `src/` (React), built into the committed `dist/` |
| `mcp/` | `hb mcp`: the MCP server, over stdio, with no dependencies |
| `skills/` | The agent skill `hb skill install` copies |
| `tests/*.test.sh` | Offline suites; `tests/e2e/` the real one; `tests/linux/` runs them on Linux |

## Rules the code follows

1. **Runs on a stock Mac and on Linux.** Bash 3.2 and BSD userland on macOS,
   bash 5 and GNU userland on Linux: no associative arrays, no `mapfile`, no
   `${var,,}`; expand possibly-empty arrays as `${a[@]+"${a[@]}"}`; and no flag
   only one userland has. What differs goes through a helper in `lib/core.sh`
   (`hb_file_mode`, `hb_sha256`, `hb_port_owner`...) or branches on
   `hb_is_macos` / `hb_is_linux`. JavaScript runs only where it is available:
   macOS's built-in engine or Node for the manifest, Node for the rest.
2. **One module, one concern.** A module declares what it needs with
   `hb_use`; commands never `source` libraries directly. Tests enforce this.
3. **Comments say why.** Most of them record a failure that already happened.
   Keep them accurate when you change the code.
4. **Validate input, quote everything.** Settings are validated in
   `lib/config.sh` before any command runs. Values written into config files are
   escaped for that format (`_hb_yq` for compose, `hb_render_template` for sed).
5. **Never print secrets.** Report variable names, not values. Incident logs go
   through `hb_redact`.
6. **Fail safe.** When unsure, refuse and say how to fix it. A gate that cannot
   decide (GitHub unreachable, say) never counts as a pass.
7. **TypeScript that Node runs as is.** `lib/node`, `dashboard/server` and
   `mcp` run on Node's own type stripping (22.18+): no npm install, no build,
   no runtime dependencies. Use erasable syntax only (no enums, parameter
   properties or namespaces) and import with `.ts` extensions;
   `npm --prefix dashboard run typecheck` checks it all.
8. **Tests with every change.** New behaviour gets a test; a bug fix gets the
   test that would have caught it. No sleeps to paper over races: wait for an
   observable state instead.

## Adding a setting

1. Give it a default in `lib/defaults.env` (`HB_NAME="${HB_NAME:-default}"`).
2. Add its key to `schema/heisenberg.schema.json`, with a `description`, the
   same `default`, and `"x-hb-env": "HB_NAME"`. Booleans that are not on/off
   set `x-hb-true` / `x-hb-false`; lists set `x-hb-join`.
3. Check its format in `hb_validate_config` (`lib/config.sh`).

`tests/config.test.sh` fails if the schema and `defaults.env` disagree on the
settings or their defaults.

## Adding a command

Create `lib/commands/<name>.sh`:

```bash
# hb-command: example
# hb-summary: One line for hb help
# hb-config:  required          # or optional / none
# hb-usage:   hb example [--flag]
# hb-help:    Longer help, as many lines as needed.

hb_use state compose

cmd_example() {
  ...
}
```

`hb help` picks it up automatically; `tests/cli.test.sh` checks the header.

## Adding a setting

Add it to `lib/defaults.env` with a comment saying what it does and why the
default is what it is, validate it in `hb_validate_config`, and add a test in
`tests/config.test.sh` for a bad value.

## Pull requests

- One topic per pull request; small is good.
- `tests/run.sh` and the node tests pass. CI runs them, and a real Docker
  end to end, on Linux; if you touched a macOS-only path (launchd, pf,
  `osascript`, BSD userland), run `tests/run.sh` on a Mac too and say so in the
  description. If you touched deploys, the gateway or the stack, run
  `tests/e2e/run.sh` too and say so in the description.
- Explain the why in the description and, where it is not obvious, in a comment.
- Commit messages: a short imperative summary (`fix(gateway): ...`,
  `feat(deploy): ...`), then the reason.

By contributing you agree that your contributions are licensed under the
[MIT License](LICENSE).
