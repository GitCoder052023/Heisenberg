# The host layer: launchd agents, the tunnel, pf. macOS only.
# shellcheck shell=bash
#
# System locations are overridable (HB_*_BIN, HB_PF_CONF...) so the tests can
# point them at temp files and stubs; nobody needs to change them otherwise.

HB_LAUNCHCTL_BIN="${HB_LAUNCHCTL_BIN:-launchctl}"
HB_PFCTL_BIN="${HB_PFCTL_BIN:-/sbin/pfctl}"
HB_PF_CONF="${HB_PF_CONF:-/etc/pf.conf}"
HB_PF_ANCHORS="${HB_PF_ANCHORS:-/etc/pf.anchors}"
HB_LAUNCH_DAEMONS="${HB_LAUNCH_DAEMONS:-/Library/LaunchDaemons}"
HB_DOCKER_SOCKET="${HB_DOCKER_SOCKET:-${HOME}/.docker/run/docker.sock}"

hb_agent_label() { echo "${HB_AGENT_PREFIX}.$1"; }
hb_agent_plist() { echo "${HB_LAUNCH_AGENTS}/$(hb_agent_label "$1").plist"; }

hb_agent_loaded() { "${HB_LAUNCHCTL_BIN}" print "gui/$(id -u)/$(hb_agent_label "$1")" >/dev/null 2>&1; }

# launchctl bootstrap fails on an already-loaded label, so unload first.
hb_agent_load() {
  local name="$1" plist label
  plist="$(hb_agent_plist "${name}")"; label="$(hb_agent_label "${name}")"
  hb_agent_loaded "${name}" && "${HB_LAUNCHCTL_BIN}" bootout "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
  "${HB_LAUNCHCTL_BIN}" bootstrap "gui/$(id -u)" "${plist}"
  "${HB_LAUNCHCTL_BIN}" enable "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
}

hb_agent_unload() {
  local label; label="$(hb_agent_label "$1")"
  "${HB_LAUNCHCTL_BIN}" bootout "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
}

# A PATH for agents: launchd starts them with almost nothing on PATH, so the
# directories of the tools they call are added explicitly.
hb_agent_path() {
  local dirs="" b d
  for b in "${HB_DOCKER_BIN}" "${HB_GIT_BIN}" "${HB_GH_BIN}" "${HB_NODE_BIN}" "${HB_CLOUDFLARED_BIN}" curl; do
    d="$(dirname "$(command -v "${b}" 2>/dev/null || echo /usr/bin/x)")"
    case ":${dirs}:" in *":${d}:"*) ;; *) dirs="${dirs:+${dirs}:}${d}" ;; esac
  done
  echo "${dirs}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
}

hb_resolve_bin() {   # name -> absolute path, or fail
  local p; p="$(command -v "$1" 2>/dev/null || true)"
  [[ -n "${p}" ]] || hb_fail "$1 not found. ${2:-}"
  [[ "${p}" == /* ]] || p="$(cd "$(dirname "${p}")" && pwd)/$(basename "${p}")"
  echo "${p}"
}

# --- Tunnel -----------------------------------------------------------------------
hb_tunnel_ready_connections() {
  curl -fsS --max-time 2 "http://127.0.0.1:${HB_TUNNEL_METRICS_PORT}/ready" 2>/dev/null \
    | sed -n 's/.*"readyConnections":\([0-9]*\).*/\1/p'
}

hb_tunnel_wait() {   # seconds
  local i n
  for ((i = 0; i < ${1:-60}; i++)); do
    n="$(hb_tunnel_ready_connections)"
    [[ -n "${n}" && "${n}" -gt 0 ]] && return 0
    sleep 1
  done
  return 1
}

# The id of the named tunnel, from `cloudflared tunnel list --output json`.
hb_tunnel_id() {
  "${HB_CLOUDFLARED_BIN}" tunnel list --output json 2>/dev/null \
    | tr '{' '\n' | grep "\"name\":\"${HB_TUNNEL_NAME}\"" \
    | sed -n 's/.*"id":"\([0-9a-f-]*\)".*/\1/p' | head -1
}

# --- pf --------------------------------------------------------------------------------
hb_pf_anchor_name() { echo "${HB_AGENT_PREFIX}"; }
hb_pf_ports() {
  local p="${HB_GATEWAY_PORT}, ${HB_ADMIN_PORT}, ${HB_TUNNEL_METRICS_PORT}"
  echo "${p}, ${HB_GRAFANA_PORT}, ${HB_PROMETHEUS_PORT}, ${HB_ALERTMANAGER_PORT}"
}
