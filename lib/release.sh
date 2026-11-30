# Moving production onto an image that is already built (rollback, revert).
# shellcheck shell=bash

hb_use state compose probe gateway

# Starts tag on the idle colour (or reuses it if it is already running that
# tag), health-checks it, moves the gateway, stands the old colour down.
hb_switch_to_tag() {
  local target="$1" color leaving
  color="$(hb_idle_color)"
  leaving="$(hb_active_color)"
  if hb_color_running "${color}" && [[ "$(hb_color_tag "${color}")" == "${target}" ]]; then
    hb_info "${target} is already running as ${color}; moving the gateway onto it"
  else
    hb_stop_color "${color}"
    hb_info "starting ${target} as ${color}"
    hb_start_color "${color}" "${target}"
    hb_probe_start
    if ! hb_color_health_wait "${color}"; then
      hb_probe_stop
      hb_warn "${target} did not answer ready as ${color}: ${HEALTH_BODY}"
      return 1
    fi
    hb_probe_stop
  fi
  hb_point_gateway_at "${color}" || return 1
  _hb_state_write current-tag "${target}"
  hb_stop_color "${leaving}"
}
