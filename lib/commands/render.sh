# hb-command: render
# hb-summary: Render the stack config and check it, without starting anything
# hb-config:  required
# hb-usage:   hb render [--check] [--color blue|green]
# hb-help:    Writes the compose file, gateway, Redis and guard config into
# hb-help:    HB_RENDERED, with the gateway pointed at the live colour (or
# hb-help:    --color). Deploys do this themselves; run it to inspect the result.
# hb-help:
# hb-help:      --check   also have Docker validate it: `nginx -t` on the gateway
# hb-help:                config and `docker compose config` on the stack.

# shellcheck source=../stack.sh
source "${HB_HOME}/lib/stack.sh"
# shellcheck source=../gatecheck.sh
source "${HB_HOME}/lib/gatecheck.sh"

cmd_render() {
  local check=0 color=""
  while (($#)); do
    case "$1" in
      --check) check=1; shift ;;
      --color) color="${2:-}"; shift 2 ;;
      *) hb_fail "unknown option: $1 (see: hb help render)" ;;
    esac
  done
  [[ -z "${color}" || "${color}" == "blue" || "${color}" == "green" ]] || hb_fail "--color must be blue or green"
  color="${color:-$(hb_active_color)}"

  hb_step "Rendering the stack (gateway -> app-${color})"
  hb_render_stack "$(hb_color_upstream "${color}")"
  hb_info "${HB_RENDERED}/compose.yml"
  hb_info "${HB_RENDERED}/nginx/"
  hb_is_on "${HB_REDIS}" && hb_info "${HB_RENDERED}/redis.conf"
  [[ -n "${HB_APP_COMMAND}" ]] && hb_info "${HB_RENDERED}/guard/"

  if ((check)); then
    hb_step "Checking with Docker"
    hb_check_rendered_stack
    hb_info "gateway config and compose file are valid"
  fi
  return 0
}
