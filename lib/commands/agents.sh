# hb-command: agents
# hb-summary: Install, remove or inspect the host agents (tunnel, watcher, governor, dashboard)
# hb-config:  required
# hb-usage:   hb agents install [tunnel|watch|governor|dash ...] | uninstall [...] | status
# hb-help:    tunnel    keeps cloudflared connected; restarted on any exit
# hb-help:    watch     runs `hb watch` every autoDeploy.intervalSeconds (auto-deploy)
# hb-help:    governor  shares the CPU with whoever is using the machine (needs node)
# hb-help:    dash      keeps the deployments dashboard (hb dash) running; opt-in
# hb-help:
# hb-help:    Without names, install/uninstall the first three; dash only by name.
# hb-help:    They run as you, with no sudo: launchd user agents on macOS
# hb-help:    (~/Library/LaunchAgents, started when you log in), systemd user
# hb-help:    units on Linux (~/.config/systemd/user, started at boot once
# hb-help:    lingering is on: sudo loginctl enable-linger $USER). The
# hb-help:    containers themselves are kept running by Docker.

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
  if hb_is_linux; then hb_need_systemd; fi
  case "${action}" in
    install)   for n in ${names}; do _agent_install "${n}"; done ;;
    uninstall) for n in ${names}; do _agent_uninstall "${n}"; done ;;
    status)    for n in ${names}; do _agent_status "${n}"; done ;;
    *)         hb_fail "usage: hb agents install | uninstall | status" ;;
  esac
}

_agent_install() {
  local name="$1"
  mkdir -p "${HB_AGENTS_DIR}" "${HB_LOG_DIR}"
  case "${name}" in
    tunnel) [[ -f "${HB_TUNNEL_CONFIG}" ]] || hb_fail "no tunnel config yet; run hb tunnel setup first" ;;
    watch)  [[ -n "${HB_CONFIG_FILE}" ]] || hb_fail "the watcher needs a config file path" ;;
    dash)   [[ -n "${HB_CONFIG_FILE}" ]] || hb_fail "the dashboard needs a config file path"
            hb_use dash
            hb_dash_prepare ;;
  esac
  if hb_is_linux; then
    hb_systemd_user_reachable
    _agent_render_systemd "${name}"
  else
    _agent_render_launchd "${name}"
  fi
  hb_agent_load "${name}"
  hb_info "${name}: loaded $(hb_agent_label "${name}")"
  if hb_is_linux && ! hb_linger_on && [[ -z "${_AGENTS_LINGER_SAID:-}" ]]; then
    _AGENTS_LINGER_SAID=1
    local user="${USER:-$(id -un)}"
    hb_warn "lingering is off for ${user}: these agents stop when you log out, and do not start at boot until you log in"
    hb_hint "turn it on (needs root): sudo loginctl enable-linger ${user}   (sudo hb harden --apply does it too)"
  fi
}

_agent_render_launchd() {
  local name="$1" plist label path
  plist="$(hb_agent_file "${name}")"; label="$(hb_agent_label "${name}")"
  path="$(hb_agent_path)"
  case "${name}" in
    tunnel)
      hb_render_template "${HB_HOME}/host/launchd/tunnel.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" \
        __CLOUDFLARED_BIN__ "$(hb_resolve_bin "${HB_CLOUDFLARED_BIN}" "$(hb_install_hint cloudflared)")" \
        __TUNNEL_CONFIG__ "${HB_TUNNEL_CONFIG}" __LOG_DIR__ "${HB_LOG_DIR}" ;;
    watch)
      hb_render_template "${HB_HOME}/host/launchd/watch.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" __HB_BIN__ "${HB_HOME}/bin/hb" \
        __CONFIG_FILE__ "${HB_CONFIG_FILE}" __PATH__ "${path}" __INTERVAL__ "${HB_WATCH_INTERVAL}" \
        __LOG_DIR__ "${HB_LOG_DIR}" ;;
    governor)
      hb_render_template "${HB_HOME}/host/launchd/governor.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" \
        __NODE_BIN__ "$(hb_resolve_bin "${HB_NODE_BIN}" "$(hb_install_hint node)")" \
        __GOVERNOR_MJS__ "${HB_HOME}/host/governor/governor.mjs" __PATH__ "${path}" \
        __STATE__ "${HB_STATE}" __COMPOSE_PROJECT__ "${HB_COMPOSE_PROJECT}" \
        __APP_CPUS__ "${HB_APP_CPUS}" __APP_CPUS_MIN__ "${HB_APP_CPUS_MIN}" \
        __APP_MEMORY__ "${HB_APP_MEMORY}" __HOST_RESERVE_CPUS__ "${HB_HOST_RESERVE_CPUS}" \
        __DOCKER_SOCKET__ "$(hb_docker_socket)" __LOG_DIR__ "${HB_LOG_DIR}" ;;
    dash)
      hb_render_template "${HB_HOME}/host/launchd/dash.plist.template" "${plist}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" __NODE_BIN__ "$(hb_require_node)" \
        __SERVER_TS__ "${HB_HOME}/dashboard/server/main.ts" __CONFIG_FILE__ "${HB_CONFIG_FILE}" \
        __PATH__ "${path}" __LOG_DIR__ "${HB_LOG_DIR}" ;;
  esac
  plutil -lint "${plist}" >/dev/null 2>&1 || ! hb_have plutil || hb_fail "rendered ${plist} is not a valid plist"
}

# The same agents as systemd user units. Values are escaped for unit files
# (hb_systemd_arg inside ExecStart's quotes, hb_systemd_value elsewhere), so a
# path with a space or a % in it comes out as written.
_agent_render_systemd() {
  local name="$1" unit label path logs
  unit="$(hb_agent_file "${name}")"; label="$(hb_agent_label "${name}")"
  path="$(hb_systemd_value "$(hb_agent_path)")"
  logs="$(hb_systemd_value "${HB_LOG_DIR}")"
  local tpl="${HB_HOME}/host/systemd"
  case "${name}" in
    tunnel)
      hb_render_template "${tpl}/tunnel.service.template" "${unit}" \
        __APP_NAME__ "${HB_APP_NAME}" \
        __CLOUDFLARED_BIN__ "$(hb_systemd_arg "$(hb_resolve_bin "${HB_CLOUDFLARED_BIN}" "$(hb_install_hint cloudflared)")")" \
        __TUNNEL_CONFIG__ "$(hb_systemd_arg "${HB_TUNNEL_CONFIG}")" __LOG_DIR__ "${logs}" ;;
    watch)
      hb_render_template "${tpl}/watch.service.template" "${unit}" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" \
        __HB_BIN__ "$(hb_systemd_arg "${HB_HOME}/bin/hb")" \
        __CONFIG_FILE__ "$(hb_systemd_arg "${HB_CONFIG_FILE}")" __PATH__ "${path}" __LOG_DIR__ "${logs}"
      hb_render_template "${tpl}/watch.timer.template" "${HB_AGENTS_DIR}/${label}.timer" \
        __APP_NAME__ "${HB_APP_NAME}" __LABEL__ "${label}" __INTERVAL__ "${HB_WATCH_INTERVAL}" ;;
    governor)
      hb_render_template "${tpl}/governor.service.template" "${unit}" \
        __APP_NAME__ "${HB_APP_NAME}" \
        __NODE_BIN__ "$(hb_systemd_arg "$(hb_resolve_bin "${HB_NODE_BIN}" "$(hb_install_hint node)")")" \
        __GOVERNOR_MJS__ "$(hb_systemd_arg "${HB_HOME}/host/governor/governor.mjs")" __PATH__ "${path}" \
        __STATE__ "$(hb_systemd_value "${HB_STATE}")" __COMPOSE_PROJECT__ "${HB_COMPOSE_PROJECT}" \
        __APP_CPUS__ "${HB_APP_CPUS}" __APP_CPUS_MIN__ "${HB_APP_CPUS_MIN}" \
        __APP_MEMORY__ "${HB_APP_MEMORY}" __HOST_RESERVE_CPUS__ "${HB_HOST_RESERVE_CPUS}" \
        __DOCKER_SOCKET__ "$(hb_systemd_value "$(hb_docker_socket)")" __LOG_DIR__ "${logs}" ;;
    dash)
      hb_render_template "${tpl}/dash.service.template" "${unit}" \
        __APP_NAME__ "${HB_APP_NAME}" __NODE_BIN__ "$(hb_systemd_arg "$(hb_require_node)")" \
        __SERVER_TS__ "$(hb_systemd_arg "${HB_HOME}/dashboard/server/main.ts")" \
        __CONFIG_FILE__ "$(hb_systemd_arg "${HB_CONFIG_FILE}")" __PATH__ "${path}" __LOG_DIR__ "${logs}" ;;
  esac
}

_agent_uninstall() {
  hb_agent_remove "$1"
  hb_info "$1: removed $(hb_agent_label "$1")"
}

_agent_status() { printf '  %-9s %s\n' "$1" "$(hb_agent_state "$1")"; }
