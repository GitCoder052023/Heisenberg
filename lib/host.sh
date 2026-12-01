# The host layer: the agents that keep things running (launchd on macOS,
# systemd user units on Linux), the tunnel, and the firewall's shared pieces.
# shellcheck shell=bash
#
# Commands call the platform-neutral hb_agent_* functions below; each one
# dispatches on hb_is_macos / hb_is_linux, so no command has to know which
# service manager it is talking to.
#
# System locations are overridable (HB_*_BIN, HB_PF_CONF, HB_SYSTEMD_SYSTEM_DIR...)
# so the tests can point them at temp files and stubs; nobody needs to change
# them otherwise.

HB_LAUNCHCTL_BIN="${HB_LAUNCHCTL_BIN:-launchctl}"
HB_PFCTL_BIN="${HB_PFCTL_BIN:-/sbin/pfctl}"
HB_PF_CONF="${HB_PF_CONF:-/etc/pf.conf}"
HB_PF_ANCHORS="${HB_PF_ANCHORS:-/etc/pf.anchors}"
HB_LAUNCH_DAEMONS="${HB_LAUNCH_DAEMONS:-/Library/LaunchDaemons}"

HB_SYSTEMCTL_BIN="${HB_SYSTEMCTL_BIN:-systemctl}"
HB_LOGINCTL_BIN="${HB_LOGINCTL_BIN:-loginctl}"
HB_TIMEDATECTL_BIN="${HB_TIMEDATECTL_BIN:-timedatectl}"
HB_NFT_BIN="${HB_NFT_BIN:-nft}"
HB_SYSTEMD_SYSTEM_DIR="${HB_SYSTEMD_SYSTEM_DIR:-/etc/systemd/system}"
HB_NFT_RULES_DIR="${HB_NFT_RULES_DIR:-/etc/heisenberg}"

# Docker Desktop's socket on macOS. On Linux it depends on the engine (Docker
# Engine, rootless, Docker Desktop for Linux), so hb_docker_socket asks Docker.
if hb_is_macos; then
  HB_DOCKER_SOCKET="${HB_DOCKER_SOCKET:-${HOME}/.docker/run/docker.sock}"
else
  HB_DOCKER_SOCKET="${HB_DOCKER_SOCKET:-}"
fi

# How messages name the machine hb runs on.
hb_host_noun() { if hb_is_macos; then echo "this Mac"; else echo "this machine"; fi; }

# How to start Docker when it is not answering.
hb_docker_start_hint() {
  if hb_is_macos; then echo "open -a Docker"; else echo "sudo systemctl start docker, or start Docker Desktop"; fi
}

# The Docker API socket the governor talks to.
hb_docker_socket() {
  if hb_is_macos; then
    if [[ -S /var/run/docker.sock ]]; then echo /var/run/docker.sock; else echo "${HB_DOCKER_SOCKET}"; fi
    return 0
  fi
  [[ -n "${HB_DOCKER_SOCKET}" ]] && { echo "${HB_DOCKER_SOCKET}"; return 0; }
  # The current context knows which engine the docker CLI (and so hb) uses.
  local h
  h="$("${HB_DOCKER_BIN}" context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
  case "${h}" in unix://*) echo "${h#unix://}"; return 0 ;; esac
  echo /var/run/docker.sock
}

# This machine's address on the local network, or nothing.
hb_lan_ip() {
  if hb_is_macos; then
    ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true
  else
    # The source address of the default route: the one other machines see.
    { ip -4 route get 1.1.1.1 2>/dev/null || true; } | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1
  fi
}

# --- Agents ------------------------------------------------------------------------
# An agent is named by its label, <agentPrefix>.<name>. On macOS that is the
# launchd label and the plist's name; on Linux the unit is <label>.service, and
# the watcher is started by <label>.timer.

hb_agent_label() { echo "${HB_AGENT_PREFIX}.$1"; }

# The file that defines the agent: its plist, or its .service unit.
hb_agent_file() {
  if hb_is_linux; then echo "${HB_AGENTS_DIR}/$(hb_agent_label "$1").service"
  else echo "${HB_AGENTS_DIR}/$(hb_agent_label "$1").plist"; fi
}
# The older name, for callers written before Linux.
hb_agent_plist() { hb_agent_file "$@"; }

# Every file the agent installs (the watcher on Linux has its timer too).
hb_agent_files() {
  hb_agent_file "$1"
  if hb_is_linux && [[ "$1" == "watch" ]]; then echo "${HB_AGENTS_DIR}/$(hb_agent_label watch).timer"; fi
}

# The systemd unit that is enabled and started: the timer for the watcher,
# which is a periodic job, and the service for the long-running ones.
hb_agent_unit() {
  if [[ "$1" == "watch" ]]; then echo "$(hb_agent_label watch).timer"; else echo "$(hb_agent_label "$1").service"; fi
}

hb_need_systemd() {
  hb_have "${HB_SYSTEMCTL_BIN}" || hb_fail "hb's agents on Linux are systemd user units, and systemctl is not here. Heisenberg needs a systemd distribution (see docs/linux.md)."
}

_hb_sysctl_user() { "${HB_SYSTEMCTL_BIN}" --user "$@"; }

# active, activating, inactive, failed... ("" when systemd cannot say).
_hb_unit_state() { { _hb_sysctl_user is-active "$1" 2>/dev/null || true; } | head -1; }

# Loaded = the service manager will run it: bootstrapped in launchd, or the
# unit started (or restarting) in systemd. A unit that ran out of restarts is
# "failed", which is not loaded.
hb_agent_loaded() {
  if hb_is_linux; then
    hb_have "${HB_SYSTEMCTL_BIN}" || return 1
    case "$(_hb_unit_state "$(hb_agent_unit "$1")")" in active|activating|reloading) return 0 ;; *) return 1 ;; esac
  else
    "${HB_LAUNCHCTL_BIN}" print "gui/$(id -u)/$(hb_agent_label "$1")" >/dev/null 2>&1
  fi
}

# Starts the agent from its installed file, now and at every login (at boot,
# with lingering, on Linux). Loading an agent that is running restarts it, so a
# re-rendered file takes effect.
hb_agent_load() {
  local name="$1" label
  label="$(hb_agent_label "${name}")"
  if hb_is_linux; then
    hb_need_systemd
    local unit was; unit="$(hb_agent_unit "${name}")"
    was="$(_hb_unit_state "${unit}")"
    _hb_sysctl_user daemon-reload
    _hb_sysctl_user enable --now "${unit}" 2>&1 | hb_indent
    if [[ "${was}" == "active" ]]; then _hb_sysctl_user restart "${unit}"; fi
    return 0
  fi
  # launchctl bootstrap fails on an already-loaded label, so unload first.
  hb_agent_loaded "${name}" && "${HB_LAUNCHCTL_BIN}" bootout "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
  "${HB_LAUNCHCTL_BIN}" bootstrap "gui/$(id -u)" "$(hb_agent_file "${name}")"
  "${HB_LAUNCHCTL_BIN}" enable "gui/$(id -u)/${label}" >/dev/null 2>&1 || true
}

# Stops the agent and keeps it from starting again, leaving its file in place
# (hb pause; hb resume loads it again).
hb_agent_unload() {
  if hb_is_linux; then
    hb_have "${HB_SYSTEMCTL_BIN}" || return 0
    # For the watcher this disables the timer only: a poll already running
    # (perhaps mid-deploy) finishes, and no new one starts.
    _hb_sysctl_user disable --now "$(hb_agent_unit "$1")" >/dev/null 2>&1 || true
    return 0
  fi
  "${HB_LAUNCHCTL_BIN}" bootout "gui/$(id -u)/$(hb_agent_label "$1")" >/dev/null 2>&1 || true
}

# Unloads the agent and deletes its files.
hb_agent_remove() {
  local f
  hb_agent_unload "$1"
  for f in $(hb_agent_files "$1"); do rm -f "${f}"; done
  if hb_is_linux && hb_have "${HB_SYSTEMCTL_BIN}"; then
    _hb_sysctl_user daemon-reload >/dev/null 2>&1 || true
    _hb_sysctl_user reset-failed "$(hb_agent_label "$1").service" >/dev/null 2>&1 || true
  fi
}

# One line for hb agents status, in the same words on both platforms.
hb_agent_state() {
  local name="$1"
  if hb_is_linux; then
    hb_need_systemd
    local unit svc state pid log="${HB_LOG_DIR}/$1.log"
    unit="$(hb_agent_unit "${name}")"; svc="$(hb_agent_label "${name}").service"
    state="$(_hb_unit_state "${unit}")"
    case "${state}" in
      active)
        pid="$({ _hb_sysctl_user show -p MainPID --value "${svc}" 2>/dev/null || true; } | head -1)"
        if [[ -n "${pid}" && "${pid}" != "0" ]]; then echo "running (pid ${pid})"
        elif [[ "${name}" == "watch" ]]; then echo "loaded (runs every ${HB_WATCH_INTERVAL}s; idle between polls is normal)"
        else echo "loaded"; fi ;;
      activating|reloading) echo "loaded, restarting (see ${log})" ;;
      *)
        if [[ -f "$(hb_agent_file "${name}")" ]]; then
          echo "installed but not loaded${state:+ (${state})} (hb agents install ${name}; log ${log})"
        else
          echo "not installed"
        fi ;;
    esac
    return 0
  fi
  if hb_agent_loaded "${name}"; then
    local info pid state="loaded"
    info="$("${HB_LAUNCHCTL_BIN}" print "gui/$(id -u)/$(hb_agent_label "${name}")" 2>/dev/null || true)"
    pid="$(sed -n 's/^[[:space:]]*pid = \([0-9]*\).*/\1/p' <<<"${info}" | head -1)"
    [[ -n "${pid}" ]] && state="running (pid ${pid})"
    [[ "${name}" == "watch" && -z "${pid}" ]] && state="loaded (runs every ${HB_WATCH_INTERVAL}s; idle between polls is normal)"
    echo "${state}"
  elif [[ -f "$(hb_agent_file "${name}")" ]]; then
    echo "installed but not loaded (hb agents install ${name})"
  else
    echo "not installed"
  fi
}

# User units run only while their user has a session, unless lingering is on:
# then they start at boot and survive logging out, which a server needs.
hb_linger_on() {
  local user="${1:-${USER:-$(id -un)}}"
  [[ "$("${HB_LOGINCTL_BIN}" show-user "${user}" -p Linger 2>/dev/null || true)" == *"Linger=yes"* ]]
}

# systemctl --user needs the user's own session bus, which su and sudo do not
# set up. Said once, plainly, instead of systemd's "Failed to connect to bus".
hb_systemd_user_reachable() {
  hb_need_systemd
  _hb_sysctl_user show-environment >/dev/null 2>&1 || hb_fail "cannot reach your systemd user manager (systemctl --user).
    Run hb as the account that runs the app, from its own login (ssh or a console),
    not through su or sudo. If XDG_RUNTIME_DIR is unset, log in again."
}

# A PATH for agents: launchd and systemd start them with almost nothing on
# PATH, so the directories of the tools they call are added explicitly.
hb_agent_path() {
  local dirs="" b d
  for b in "${HB_DOCKER_BIN}" "${HB_GIT_BIN}" "${HB_GH_BIN}" "${HB_NODE_BIN}" "${HB_CLOUDFLARED_BIN}" curl; do
    d="$(dirname "$(command -v "${b}" 2>/dev/null || echo /usr/bin/x)")"
    case ":${dirs}:" in *":${d}:"*) ;; *) dirs="${dirs:+${dirs}:}${d}" ;; esac
  done
  if hb_is_linux; then
    echo "${dirs}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  else
    echo "${dirs}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  fi
}

hb_resolve_bin() {   # name -> absolute path, or fail
  local p; p="$(command -v "$1" 2>/dev/null || true)"
  [[ -n "${p}" ]] || hb_fail "$1 not found. ${2:-}"
  [[ "${p}" == /* ]] || p="$(cd "$(dirname "${p}")" && pwd)/$(basename "${p}")"
  echo "${p}"
}

# A value made safe for a systemd unit file. systemd expands % specifiers in
# every setting; an ExecStart argument (written in double quotes) also treats
# \ and " as escapes and $ as a variable.
hb_systemd_value() { printf '%s' "$1" | sed -e 's/%/%%/g'; }
hb_systemd_arg()   { printf '%s' "$1" | sed -e 's/%/%%/g' -e 's/[\\"]/\\&/g' -e 's/\$/$$/g'; }

# --- Tunnel -----------------------------------------------------------------------
# Where cloudflared serves its metrics: the loopback, or on Docker Engine the
# bridge address, so the monitoring stack's containers can read them too
# (hb_container_host_ip). The address is local to this machine either way.
hb_tunnel_metrics_addr() {
  local ip; ip="$(hb_container_host_ip)"
  printf '%s' "${ip:-127.0.0.1}"
}

# Read from the tunnel's own config, so the probe asks where cloudflared listens
# even when Docker (which decides the bridge address) is down.
hb_tunnel_ready_connections() {
  local addr
  addr="$(sed -n 's/^metrics:[[:space:]]*\([0-9.]*\):[0-9]*$/\1/p' "${HB_TUNNEL_CONFIG}" 2>/dev/null | head -1)"
  curl -fsS --max-time 2 "http://${addr:-127.0.0.1}:${HB_TUNNEL_METRICS_PORT}/ready" 2>/dev/null \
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

# --- Firewall ----------------------------------------------------------------------
# The ports Heisenberg publishes; the firewall closes them to the network.
hb_fw_ports() {
  local p="${HB_GATEWAY_PORT}, ${HB_ADMIN_PORT}, ${HB_TUNNEL_METRICS_PORT}"
  echo "${p}, ${HB_GRAFANA_PORT}, ${HB_PROMETHEUS_PORT}, ${HB_ALERTMANAGER_PORT}"
}
hb_pf_ports() { hb_fw_ports; }
hb_pf_anchor_name() { echo "${HB_AGENT_PREFIX}"; }
# nftables names are identifiers: the agent prefix with its dots and dashes as _.
hb_nft_table_name() { echo "${HB_AGENT_PREFIX}" | tr '.-' '__'; }
