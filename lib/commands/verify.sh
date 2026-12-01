# hb-command: verify
# hb-summary: Check the whole path, from the internet to the app, end to end
# hb-config:  required
# hb-usage:   hb verify [--local]
# hb-help:    Read-only. The stack is up and ready; the gateway answers the public
# hb-help:    hostname and closes anything else; nothing is published beyond
# hb-help:    loopback or reachable from the local network; the tunnel is
# hb-help:    connected; https://<domain> answers through Cloudflare; the
# hb-help:    agents are loaded. --local skips the internet checks.

hb_use state compose host

_v_ok=0; _v_warn=0; _v_bad=0
_vok()   { _v_ok=$((_v_ok + 1));     printf '  %sok%s    %s\n' "${HB_GREEN}" "${HB_RESET}" "$1"; }
_vwarn() { _v_warn=$((_v_warn + 1)); printf '  %swarn%s  %s\n' "${HB_YELLOW}" "${HB_RESET}" "$1"; }
_vbad()  { _v_bad=$((_v_bad + 1));   printf '  %sFAIL%s  %s\n' "${HB_RED}" "${HB_RESET}" "$1"; }
# curl prints 000 itself when it cannot connect; || true only keeps set -e quiet.
_vcode() { local c; c="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "${HB_VERIFY_TIMEOUT:-5}" "$@" 2>/dev/null || true)"; echo "${c:-000}"; }

cmd_verify() {
  local local_only=0
  case "${1:-}" in --local) local_only=1 ;; "") ;; *) hb_fail "unknown option: $1" ;; esac
  printf '%sHeisenberg verify%s  %s (%s)\n\n' "${HB_BOLD}" "${HB_RESET}" "${HB_APP_NAME}" "${HB_SERVER_NAME}"

  # --- The stack -------------------------------------------------------------
  if ! "${HB_DOCKER_BIN}" info >/dev/null 2>&1; then
    _vbad "Docker is not running"; _v_summary; return 1
  fi
  local tag; tag="$(hb_current_tag)"
  if [[ -z "${tag}" ]]; then
    _vbad "nothing is deployed yet (hb deploy)"; _v_summary; return 1
  fi
  local color; color="$(hb_active_color)"
  if hb_color_running "${color}"; then _vok "app-${color} running ${tag}"; else _vbad "app-${color} (${tag}) is not running"; fi
  if hb_gateway_running; then _vok "gateway running"; else _vbad "gateway is not running"; fi

  local gw="http://127.0.0.1:${HB_GATEWAY_PORT}" host=(-H "Host: ${HB_SERVER_NAME}")
  [[ "$(_vcode "http://127.0.0.1:${HB_ADMIN_PORT}${HB_READY_PATH}")" == 2* ]] \
    && _vok "app answers ready (admin port)" || _vbad "app does not answer ready on ${HB_READY_PATH}"
  [[ "$(_vcode "${host[@]}" "${gw}${HB_HEALTH_PATH}")" == 2* ]] \
    && _vok "gateway serves ${HB_SERVER_NAME}${HB_HEALTH_PATH}" || _vbad "gateway does not serve ${HB_HEALTH_PATH} for ${HB_SERVER_NAME}"
  [[ "$(_vcode "${host[@]}" "${gw}${HB_READY_PATH}")" == 404 ]] \
    && _vok "readiness is not public" || _vbad "readiness is reachable through the public gateway"
  if curl -s --max-time 3 -o /dev/null -H "Host: not-${HB_SERVER_NAME}" "${gw}/" 2>/dev/null; then
    _vbad "the gateway answers a hostname it does not serve"
  else
    _vok "unknown hostnames get no response"
  fi

  # --- Exposure ----------------------------------------------------------------
  local mappings bad_maps
  mappings="$(for c in $(hb_compose_all ps -q 2>/dev/null); do "${HB_DOCKER_BIN}" port "${c}"; done)"
  local host_ip; host_ip="$(hb_container_host_ip)"
  bad_maps="$(grep -v '127\.0\.0\.1:' <<<"${mappings}" | grep -v '^$' | { if [[ -n "${host_ip}" ]]; then grep -vF "${host_ip}:"; else cat; fi; } || true)"
  if [[ -z "${bad_maps}" ]]; then
    _vok "every published port is on 127.0.0.1${host_ip:+ (and the Docker bridge address ${host_ip}, for containers)}"
  else
    _vbad "published beyond loopback: ${bad_maps//$'\n'/; }"
  fi
  local lan
  lan="$(hb_lan_ip)"
  if [[ -n "${lan}" ]]; then
    if curl -s --max-time 2 -o /dev/null "http://${lan}:${HB_GATEWAY_PORT}/" 2>/dev/null; then
      _vbad "the gateway is reachable from the local network at ${lan}:${HB_GATEWAY_PORT}"
    else
      _vok "not reachable from the local network (${lan})"
    fi
  fi

  # --- Host agents ----------------------------------------------------------------
  local a
  for a in tunnel watch governor; do
    if hb_agent_loaded "${a}"; then _vok "agent ${a} loaded"
    elif [[ "${a}" == "tunnel" ]]; then _vbad "agent tunnel is not loaded (hb agents install tunnel)"
    else _vwarn "agent ${a} is not loaded (hb agents install ${a})"; fi
  done

  # --- The internet -----------------------------------------------------------------
  if ((local_only)); then
    _vwarn "internet checks skipped (--local)"
  elif hb_offline; then
    _vwarn "paused on purpose ($(cat "${HB_STATE}/offline")); internet checks skipped"
  else
    local n; n="$(hb_tunnel_ready_connections)"
    if [[ -n "${n}" && "${n}" -gt 0 ]]; then _vok "tunnel connected (${n} connections)"; else _vbad "tunnel is not connected"; fi
    local pub; pub="$(HB_VERIFY_TIMEOUT=15 _vcode "https://${HB_SERVER_NAME}${HB_HEALTH_PATH}")"
    if [[ "${pub}" == 2* ]]; then _vok "https://${HB_SERVER_NAME}${HB_HEALTH_PATH} answers ${pub} through Cloudflare"
    else _vbad "https://${HB_SERVER_NAME}${HB_HEALTH_PATH} answers ${pub}"; fi
  fi
  _v_summary
  ((_v_bad == 0))
}

_v_summary() { printf '\n  %d ok, %d warnings, %d problems\n' "${_v_ok}" "${_v_warn}" "${_v_bad}"; }
