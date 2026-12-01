# hb-command: mcp
# hb-summary: Let an AI agent operate hb over MCP (stdio), or print how to register it
# hb-config:  required
# hb-usage:   hb mcp [serve | config [--name NAME] | check]
# hb-help:    An MCP server for this app, for Claude Code, Claude Desktop, Cursor
# hb-help:    or any MCP client. Its tools read production, deployments, CI job
# hb-help:    logs, runners, incidents and logs, and run hb commands (deploy,
# hb-help:    rollback, pause/resume, runners, re-run CI...) as actions shared
# hb-help:    with the dashboard's Activity log. None can skip the CI gate.
# hb-help:
# hb-help:      serve    speak MCP on stdin/stdout (the default; what a client runs)
# hb-help:      config   print ready-to-paste registration for MCP clients;
# hb-help:               --name sets the server's name (default: heisenberg)
# hb-help:      check    start the server as a client would and list its tools
# hb-help:
# hb-help:    It needs Node 22.18 or later; nothing to npm install. The agent
# hb-help:    skill that teaches an agent to use it: hb skill install.
# hb-help:    More in docs/agents.md.

hb_use nodejs

cmd_mcp() {
  local sub="${1:-serve}"
  (($#)) && shift
  case "${sub}" in
    serve)  (($# == 0)) || hb_fail "hb mcp serve takes no options"; _mcp_serve ;;
    config) _mcp_config "$@" ;;
    check)  (($# == 0)) || hb_fail "hb mcp check takes no options"; _mcp_check ;;
    *)      hb_fail "unknown subcommand: ${sub} (see: hb help mcp)" ;;
  esac
}

# stdout belongs to the protocol from the first byte: nothing may be printed
# before exec, or the client drops the connection.
_mcp_serve() {
  local node
  node="$(hb_require_node)" || exit 1
  exec "${node}" --disable-warning=ExperimentalWarning "${HB_HOME}/mcp/server.ts" --config "${HB_CONFIG_FILE}"
}

_mcp_config() {
  local name="heisenberg"
  while (($#)); do
    case "$1" in
      --name)   [[ $# -ge 2 ]] || hb_fail "--name needs a value"; name="$2"; shift 2 ;;
      --name=*) name="${1#--name=}"; shift ;;
      *)        hb_fail "unknown option: $1 (see: hb help mcp)" ;;
    esac
  done
  [[ "${name}" =~ ^[A-Za-z0-9_-]{1,64}$ ]] || hb_fail "--name: letters, digits, - and _ only"

  local hb="${HB_HOME}/bin/hb" cfg="${HB_CONFIG_FILE}"
  # Apps started from the Dock (Claude Desktop, Cursor) get a PATH without
  # Homebrew, and ones started from a Linux desktop launcher one without nvm's
  # or ~/.local/bin, so `hb mcp` would not find node. Their entry carries one.
  local path node_bin node_dir
  if hb_is_linux; then
    path="/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"
  else
    path="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  fi
  node_bin="$(command -v "${HB_NODE_BIN}" 2>/dev/null || true)"
  if [[ -n "${node_bin}" ]]; then
    node_dir="$(dirname "${node_bin}")"
    case ":${path}:" in *":${node_dir}:"*) ;; *) path="${node_dir}:${path}" ;; esac
  fi

  cat <<EOF
# Claude Code (add --scope user to have it in every project):
claude mcp add ${name} -- $(printf '%q' "${hb}") --config $(printf '%q' "${cfg}") mcp

# Claude Desktop (claude_desktop_config.json), Cursor (.cursor/mcp.json) and
# other clients that read an "mcpServers" object:
{
  "mcpServers": {
    $(hb_json_string "${name}"): {
      "command": $(hb_json_string "${hb}"),
      "args": ["--config", $(hb_json_string "${cfg}"), "mcp"],
      "env": { "PATH": $(hb_json_string "${path}") }
    }
  }
}
EOF
  if [[ -z "${node_bin}" ]]; then
    printf '\n# warning: node (%s) is not on this PATH; install Node %s or later before registering.\n' "${HB_NODE_BIN}" "${HB_NODE_MIN}" >&2
  fi
}

_mcp_check() {
  local node
  node="$(hb_require_node)" || exit 1
  "${node}" --disable-warning=ExperimentalWarning "${HB_HOME}/mcp/check.ts" --hb "${HB_HOME}/bin/hb" --config "${HB_CONFIG_FILE}"
}
