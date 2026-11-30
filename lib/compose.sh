# Docker Compose for the runtime stack, and starting/stopping colours.
# shellcheck shell=bash

hb_use state

# Every compose call goes through here so they all see the same tags.
# COMPOSE_PROFILES keeps the idle colour from starting by accident: a bare
# `up -d` brings up only the colour that is supposed to be live.
_hb_compose() {
  local profiles="$1"; shift
  mkdir -p "${HB_STATE}/budget"
  HB_TAG_BLUE="$(hb_color_tag blue)" \
  HB_TAG_GREEN="$(hb_color_tag green)" \
  COMPOSE_PROFILES="${profiles}" \
    "${HB_DOCKER_BIN}" compose -p "${HB_COMPOSE_PROJECT}" -f "${HB_RENDERED}/compose.yml" "$@"
}

hb_compose()       { _hb_compose "$(hb_active_color)" "$@"; }

hb_compose_all()   { _hb_compose "blue,green" "$@"; }

hb_compose_color() { local c="$1"; shift; _hb_compose "${c}" "$@"; }

hb_require_docker() {
  hb_have "${HB_DOCKER_BIN}" || hb_fail "docker is not installed (Docker Desktop)"
  "${HB_DOCKER_BIN}" info >/dev/null 2>&1 || hb_fail "the Docker daemon is not running. Start it with: open -a Docker"
}

hb_color_container() { hb_compose_all ps -q "$(hb_color_service "$1")" 2>/dev/null | head -1; }

hb_color_running()   { [[ -n "$(hb_color_container "$1")" ]]; }

hb_start_color() {   # colour tag
  hb_set_color_tag "$1" "$2"
  hb_compose_color "$1" up -d "$(hb_color_service "$1")" 2>&1 | hb_indent
}

hb_stop_color() {
  hb_color_running "$1" || return 0
  hb_compose_color "$1" rm -sf "$(hb_color_service "$1")" >/dev/null 2>&1 || true
}

hb_gateway_running() { [[ -n "$(hb_compose_all ps -q nginx 2>/dev/null)" ]]; }
