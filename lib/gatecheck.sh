# Validating rendered config with the real tools, inside throwaway containers.
# shellcheck shell=bash

# nginx -t against the rendered gateway, with the app upstream names resolved
# to loopback so the check does not need the app running.
hb_check_gateway() {
  local out
  if ! out="$("${HB_DOCKER_BIN}" run --rm --network none \
      --add-host "app-blue:127.0.0.1" --add-host "app-green:127.0.0.1" \
      -v "${HB_RENDERED}/nginx/nginx.conf:/etc/nginx/nginx.conf:ro" \
      -v "${HB_RENDERED}/nginx:/etc/nginx/heisenberg:ro" \
      --entrypoint nginx "${HB_NGINX_IMAGE}" -t 2>&1)"; then
    printf '%s\n' "${out}" | hb_indent >&2
    hb_fail "nginx rejected the rendered gateway config"
  fi
}

hb_check_compose() {
  local out
  if ! out="$(HB_TAG_BLUE=check HB_TAG_GREEN=check COMPOSE_PROFILES=blue,green \
      "${HB_DOCKER_BIN}" compose -f "${HB_RENDERED}/compose.yml" config -q 2>&1)"; then
    printf '%s\n' "${out}" | hb_indent >&2
    hb_fail "docker compose rejected the rendered stack"
  fi
}

hb_check_rendered_stack() {
  "${HB_DOCKER_BIN}" info >/dev/null 2>&1 || hb_fail "the Docker daemon is not running (open -a Docker)"
  hb_check_gateway
  hb_check_compose
}
