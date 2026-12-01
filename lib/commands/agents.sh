# hb-command: agents
# hb-summary: Install, remove or inspect the launchd agents (tunnel, watcher, governor, dashboard)
# hb-config:  required
# hb-usage:   hb agents install [tunnel|watch|governor|dash ...] | uninstall [...] | status
# hb-help:    tunnel    keeps cloudflared connected; restarted on any exit
# hb-help:    watch     runs `hb watch` every autoDeploy.intervalSeconds (auto-deploy)
# hb-help:    governor  shares the CPU with whoever is using the Mac (needs node)
# hb-help:    dash      keeps the deployments dashboard (hb dash) running; opt-in
# hb-help:
# hb-help:    Without names, install/uninstall the first three; dash only by name. They are user agents
# hb-help:    (~/Library/LaunchAgents), so they run once you log in, as you; no
# hb-help:    sudo. The containers themselves are kept running by Docker.

hb_use host nodejs

_AGENTS="tunnel watch governor dash"
# What install/uninstall/status mean without names. The dashboard is opt-in.
_AGENTS_DEFAULT="tunnel watch governor"

cmd_agents() {
  local action="${1:-status}"; (($#)) && shift
  local names="${*:-${_AGENTS_DEFAULT}}" n
  [[ "${action}" == "status" && $# -eq 0 ]] && names="${_AGENTS}"
  for n in ${names}; do
    case " ${_AGENTS} " in *" ${n} "*) ;; *) hb_fail "unknown agent: ${n} (tunnel, watch, governor, dash)" ;; esac
  done
  case "${action}" in
    install)   for n in ${names}; do _agent_install "${n}"; done ;;
    uninstall) for n in ${names}; do _agent_uninstall "${n}"; done ;;
    status)    for n in ${names}; do _agent_status "${n}"; done ;;
    *)         hb_fail "usage: hb agents install | uninstall | status" ;;
  esac
}

_agent_install() {
  local name="$1" plist label path
  plist="$(hb_agent_plist "${name}")"; label="$(hb_agent_label "${name}")"
  path="$(hb_agent_path)"
  mkdir -p "${HB_LAUNCH_AGENTS}" "${HB_LOG_DIR}"
  case "${name}" in
    tunnel)
      [[ -f "${HB_TUNNEL_CONFIG}" ]] || hb_fail "no tunnel config yet; run hb tunnel setup first"
      hb_render_template "${HB_HOME}/host/launchd/tunnel.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" \
        __CLOUDFLARED_BIN__ "$(hb_resolve_bin "${HB_CLOUDFLARED_BIN}" "brew install cloudflared")" \
        __TUNNEL_CONFIG__ "${HB_TUNNEL_CONFIG}" __LOG_DIR__ "${HB_LOG_DIR}" ;;
    watch)
      [[ -n "${HB_CONFIG_FILE}" ]] || hb_fail "the watcher needs a config file path"
      hb_render_template "${HB_HOME}/host/launchd/watch.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" __HB_BIN__ "${HB_HOME}/bin/hb" \
        __CONFIG_FILE__ "${HB_CONFIG_FILE}" __PATH__ "${path}" __INTERVAL__ "${HB_WATCH_INTERVAL}" \
        __LOG_DIR__ "${HB_LOG_DIR}" ;;
    governor)
      local sock="${HB_DOCKER_SOCKET}"
      [[ -S /var/run/docker.sock ]] && sock=/var/run/docker.sock
      hb_render_template "${HB_HOME}/host/launchd/governor.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" \
        __NODE_BIN__ "$(hb_resolve_bin "${HB_NODE_BIN}" "brew install node")" \
        __GOVERNOR_MJS__ "${HB_HOME}/host/governor/governor.mjs" __PATH__ "${path}" \
        __STATE__ "${HB_STATE}" __COMPOSE_PROJECT__ "${HB_COMPOSE_PROJECT}" \
        __APP_CPUS__ "${HB_APP_CPUS}" __APP_CPUS_MIN__ "${HB_APP_CPUS_MIN}" \
        __APP_MEMORY__ "${HB_APP_MEMORY}" __HOST_RESERVE_CPUS__ "${HB_HOST_RESERVE_CPUS}" \
        __DOCKER_SOCKET__ "${sock}" __LOG_DIR__ "${HB_LOG_DIR}" ;;
    dash)
      [[ -n "${HB_CONFIG_FILE}" ]] || hb_fail "the dashboard needs a config file path"
      hb_use dash
      hb_dash_prepare
      hb_render_template "${HB_HOME}/host/launchd/dash.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" __NODE_BIN__ "$(hb_require_node)" \
        __SERVER_TS__ "${HB_HOME}/dashboard/server/main.ts" __CONFIG_FILE__ "${HB_CONFIG_FILE}" \
        __PATH__ "${path}" __LOG_DIR__ "${HB_LOG_DIR}" ;;
  esac
  plutil -lint "${plist}" >/dev/null 2>&1 || ! hb_have plutil || hb_fail "rendered ${plist} is not a valid plist"
  hb_agent_load "${name}"
  hb_info "${name}: loaded ${label}"
}

_agent_uninstall() {
  local plist; plist="$(hb_agent_plist "$1")"
  hb_agent_unload "$1"
  rm -f "${plist}"
  hb_info "$1: removed $(hb_agent_label "$1")"
}

_agent_status() {
  local name="$1" state="not installed"
  if hb_agent_loaded "${name}"; then
    state="loaded"
    local info pid
    info="$("${HB_LAUNCHCTL_BIN}" print "gui/$(id -u)/$(hb_agent_label "${name}")" 2>/dev/null || true)"
    pid="$(sed -n 's/^[[:space:]]*pid = \([0-9]*\).*/\1/p' <<<"${info}" | head -1)"
    [[ -n "${pid}" ]] && state="running (pid ${pid})"
    [[ "${name}" == "watch" && -z "${pid}" ]] && state="loaded (runs every ${HB_WATCH_INTERVAL}s; idle between polls is normal)"
  elif [[ -f "$(hb_agent_plist "${name}")" ]]; then
    state="installed but not loaded (hb agents install ${name})"
  fi
  printf '  %-9s %s\n' "${name}" "${state}"
}
