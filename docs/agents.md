# AI agents: the MCP server and the skill

Heisenberg comes with two things for AI agents such as Claude Code, Claude
Desktop or Cursor:

- **An MCP server**, `hb mcp`, that gives an agent tools to read production,
  deployments, CI job logs, runners, incidents and logs, and to run hb
  commands: deploy, roll back, pause auto-deploy, planned downtime, start or
  stop the runners, re-run or cancel CI.
- **An agent skill**, `skills/heisenberg`, that teaches an agent how
  Heisenberg works and how to operate it safely: the mental model, how to
  read the situation, playbooks for the common jobs, and rules it must not
  break. It works with or without the MCP server.

Both need nothing installed beyond hb itself; the server runs on Node 22.18 or
later with no npm install.

## The MCP server

### Register it

`hb mcp config` prints the registration for this app, with absolute paths:

```bash
cd ~/code/shop            # the app's repository, where heisenberg.json is
hb mcp config
```

For Claude Code it prints a command like:

```bash
claude mcp add heisenberg -- /path/to/heisenberg/bin/hb --config /path/to/shop/heisenberg.json mcp
```

Add `--scope user` to have it in every project. For Claude Desktop
(`claude_desktop_config.json`), Cursor (`.cursor/mcp.json`) and other clients
that read an `mcpServers` object, it prints the JSON entry: `command` is hb,
`args` are `--config <manifest> mcp`, and an `env.PATH` that includes Homebrew,
because apps started from the Dock do not get your shell's PATH.

Several apps on one Mac: register one server per app, each with its own
`--config`, and give them different names (`hb mcp config --name shop-api`).

`hb mcp check` starts the server exactly as a client would and checks it
answers: initialize, the tool list, and a call that loads the manifest.

### What it is

The server speaks MCP over stdio (newline-delimited JSON-RPC 2.0), protocol
versions 2025-06-18, 2025-03-26 and 2024-11-05. It is a single file,
`mcp/server.ts`, built on the same core as the dashboard (`lib/node`), so the
two never disagree about what is live or what a button does.

It reads the manifest through `hb config --json`, the same resolution every hb
command uses, and loads it again when the file changes. A manifest that does
not load is reported by every tool call, with hb's own message, so the agent
can see what is wrong and fix it.

### Tools

Every tool is available; each has an input schema, an output schema and
annotations saying whether it is read-only or destructive, so clients can ask
before the destructive ones.

**Read** (change nothing):

| Tool | |
| --- | --- |
| `hb_overview` | Start here: what is live, paused, offline, the deploy lock, running actions, alerts |
| `hb_production` | Live, previous and last-good tags, colours, health, containers, images on disk, failed releases, incidents |
| `hb_deployments` | Recent commits with their CI and deploy status |
| `hb_deployment` | One commit: runs, jobs and their extracted failures, deploy attempts gate by gate, incidents |
| `hb_job_log` | A CI job's log: the extracted failures and the tail, saying what was left out |
| `hb_runners` | The self-hosted runners, queued runs, guards |
| `hb_config` | The resolved settings and paths (never the secrets file) |
| `hb_incident` | List incident reports, or read one |
| `hb_actions`, `hb_action` | Recent actions; one action's output, optionally waiting for it to end |
| `hb_logs` | The app's, gateway's or Redis's last lines (`hb logs`) |

**Change** (each runs one hb command as an action):

| Tool | Runs |
| --- | --- |
| `hb_deploy {sha, force?}` | `hb deploy <sha> [--force]` |
| `hb_rollback {tag?}` | `hb rollback [tag]` |
| `hb_autodeploy {state}` | `hb watch pause` / `hb watch resume` |
| `hb_offline`, `hb_online` | `hb pause`, `hb resume` |
| `hb_runners_up`, `hb_runners_down` | `hb runners up`, `hb runners down` |
| `hb_ci_rerun_failed {runId}`, `hb_ci_cancel {runId}` | `gh run rerun --failed`, `gh run cancel` |
| `hb_verify {local?}`, `hb_doctor`, `hb_status` | `hb verify`, `hb doctor`, `hb status --public` (read-only checks) |

A change tool waits up to `waitSeconds` (default 60, at most 900) for its
action to finish, then returns the record, the last output lines and what to
do next. A deploy usually takes longer; the agent follows it with
`hb_action`.

### Safety design

- **The CI gate cannot be skipped.** No tool can build `hb deploy
  --skip-ci-gate`. Waiving the gate is a decision for a person at a terminal.
- **Actions are hb commands.** The server has no deploy logic of its own and
  no free-form command: each change tool is one entry in a fixed table
  (`lib/node/actions.ts`) with validated arguments. hb deploy and hb rollback
  carry every gate, lock and rollback exactly as they do in a terminal.
- **One log of everything.** Every action, whether started from the
  dashboard or by an agent, is recorded under `<paths.root>/actions` with who
  started it, and shows on the dashboard's Activity page.
- **Detached.** Actions run in their own process group. If the client or the
  server stops mid-deploy, the deploy carries on and records its result.
- **One at a time.** Deploys, rollbacks, downtime and runner changes are
  exclusive: starting one while another runs is refused, saying which.
- **Never interrupted.** A deploy or rollback cannot be stopped part-way; it
  could leave production between colours.
- **Strict inputs.** SHAs are 7-40 hex characters, tags 12, run and job ids
  positive integers; unknown arguments are refused.
- **No secrets.** The server never reads the secrets file. Incident reports
  are already redacted when hb writes them.
- **stdout is protocol only.** Logs go to stderr.

The tool descriptions teach the safe workflow too: read `hb_deployment` before
deploying, a failed deploy has already rolled itself back, `force` only after
a fix, prefer `hb_rollback` when production is unhealthy, never edit state
files.

## The skill

`skills/heisenberg/SKILL.md` is an [Agent Skill](https://docs.claude.com/en/docs/agents-and-tools/agent-skills/overview):
a description that tells the agent when to load it (operating, deploying,
debugging or configuring an app hosted with hb, or editing heisenberg.json),
then the mental model, playbooks and safety rules. Longer reference material is
in `skills/heisenberg/references/`.

Install it for every project:

```bash
hb skill install                      # copies it to ~/.claude/skills/heisenberg
```

or for one project only:

```bash
hb skill install --dir .claude/skills
```

An existing copy is left alone; after updating Heisenberg, run it again with
`--force`. `hb skill path` prints where the skill is in your checkout, for
clients that load skills from elsewhere.
