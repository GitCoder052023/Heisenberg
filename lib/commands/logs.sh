# hb-command: logs
# hb-summary: Show the app, gateway or Redis logs
# hb-config:  required
# hb-usage:   hb logs [app|gateway|redis|all] [-f] [--since 10m] [--tail N]
# hb-help:    "app" is the live colour. The gateway log is one JSON line per request.

# shellcheck source=../deploy.sh
source "${HB_HOME}/lib/deploy.sh"

cmd_logs() {
  local which="app" args=()
  while (($#)); do
    case "$1" in
      app|gateway|redis|all) which="$1" ;;
      -f|--follow) args+=(--follow) ;;
      --since) args+=(--since "${2:-}"); shift ;;
      --tail)  args+=(--tail "${2:-}"); shift ;;
      *) hb_fail "unknown option: $1 (see: hb help logs)" ;;
    esac
    shift
  done
  [[ -f "${HB_RENDERED}/compose.yml" ]] || hb_fail "nothing has been deployed yet"
  local services=()
  case "${which}" in
    app)     services=("$(hb_color_service "$(hb_active_color)")") ;;
    gateway) services=(nginx) ;;
    redis)   services=(redis) ;;
    all)     services=() ;;
  esac
  hb_compose_all logs --no-color ${args[@]+"${args[@]}"} ${services[@]+"${services[@]}"}
}
