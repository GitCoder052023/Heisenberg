# State on disk: which colour is live, which tag each colour runs, which
# releases failed. Plain files under $HB_STATE, so every command (and a human
# with cat) agrees on what is deployed.
# shellcheck shell=bash

_hb_state_read() { [[ -f "${HB_STATE}/$1" ]] && tr -d '[:space:]' <"${HB_STATE}/$1" || echo ""; }

_hb_state_write() { mkdir -p "${HB_STATE}"; printf '%s\n' "$2" >"${HB_STATE}/$1"; }

hb_current_tag()   { _hb_state_read current-tag; }

hb_previous_tag()  { _hb_state_read previous-tag; }

hb_last_good_tag() { _hb_state_read last-good-tag; }

hb_current_sha()   { _hb_state_read current-sha; }

# One marker per release that failed a gate, so the watcher does not redeploy
# (and re-roll-back) the same broken commit every poll.
hb_release_failed()       { [[ -f "${HB_STATE}/failed-releases/$1" ]]; }

hb_mark_release_failed()  { mkdir -p "${HB_STATE}/failed-releases"; printf '%s\n' "$2" >"${HB_STATE}/failed-releases/$1"; }

hb_clear_release_failed() { rm -f "${HB_STATE}/failed-releases/$1"; }

hb_autodeploy_paused() { [[ -f "${HB_STATE}/autodeploy-paused" ]]; }

# The app runs as one of two interchangeable services, app-blue and app-green.
# One serves; the other is where the next release is proved before it gets any
# traffic. Which one is live is a file, so every command agrees.
hb_active_color() {
  local c=""
  [[ -f "${HB_STATE}/active-color" ]] && c="$(tr -d '[:space:]' <"${HB_STATE}/active-color")"
  case "${c}" in blue|green) echo "${c}" ;; *) echo "blue" ;; esac
}

hb_idle_color()     { [[ "$(hb_active_color)" == "blue" ]] && echo "green" || echo "blue"; }

hb_color_service()  { echo "app-$1"; }

hb_color_upstream() { echo "app-$1:${HB_APP_PORT}"; }

hb_color_tag()      { local f="${HB_STATE}/tag-$1"; [[ -f "${f}" ]] && tr -d '[:space:]' <"${f}" || echo ""; }

hb_set_color_tag()  { mkdir -p "${HB_STATE}"; printf '%s\n' "$2" >"${HB_STATE}/tag-$1"; }

hb_set_active_color() { mkdir -p "${HB_STATE}"; printf '%s\n' "$1" >"${HB_STATE}/active-color"; }

# Planned downtime (hb pause): the tunnel is down on purpose.
hb_offline() { [[ -f "${HB_STATE}/offline" ]]; }
