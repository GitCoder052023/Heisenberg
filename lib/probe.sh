# Asking a colour whether it is ready, from inside the compose network.
# shellcheck shell=bash disable=SC2034
# SC2034 is off for this file: the probes return the last readiness answer in HEALTH_BODY.

hb_use state

# A colour is asked directly, inside the compose network, before it gets any
# traffic. Nothing is published to do it. The probe is a small long-lived
# container on the edge network (the gateway image, for its busybox wget), so
# it works on the very first deploy when no gateway exists yet, and needs
# nothing from the app's image.
HB_PROBE_NAME="${HB_COMPOSE_PROJECT}-probe"

hb_probe_start() {
  "${HB_DOCKER_BIN}" rm -f "${HB_PROBE_NAME}" >/dev/null 2>&1 || true
  "${HB_DOCKER_BIN}" run -d --rm --name "${HB_PROBE_NAME}" \
    --network "${HB_COMPOSE_PROJECT}_edge" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 32m --pids-limit 32 \
    --label "${HB_LABEL_PREFIX}.app=${HB_APP_NAME}" --label "${HB_LABEL_PREFIX}.role=probe" \
    --entrypoint sleep "${HB_NGINX_IMAGE}" 3600 >/dev/null
}

hb_probe_stop() { "${HB_DOCKER_BIN}" rm -f "${HB_PROBE_NAME}" >/dev/null 2>&1 || true; }

# Prints the readiness body; fails unless the answer is 2xx (busybox wget exits
# non-zero otherwise) and matches HB_READY_MATCH when that is set.
hb_color_probe() {
  local body
  body="$("${HB_DOCKER_BIN}" exec "${HB_PROBE_NAME}" wget -q -O - -T 3 \
    "http://$(hb_color_upstream "$1")${HB_READY_PATH}" 2>/dev/null | head -c 2000)" || return 1
  printf '%s' "${body}"
  [[ -z "${HB_READY_MATCH}" ]] || grep -Eq -- "${HB_READY_MATCH}" <<<"${body}"
}

# Waits up to HB_HEALTH_ATTEMPTS seconds for a colour to answer ready.
hb_color_health_wait() {
  local color="$1" attempts="${2:-${HB_HEALTH_ATTEMPTS}}" i body=""
  for ((i = 0; i < attempts; i++)); do
    if body="$(hb_color_probe "${color}")"; then HEALTH_BODY="${body}"; return 0; fi
    sleep 1
  done
  HEALTH_BODY="${body:-no answer}"
  return 1
}

# One ready answer can be one lucky worker. Before taking traffic the colour
# must answer ready HB_WARMUP_PROBES times in a row.
hb_color_warm_up() {
  local color="$1" streak=0 body deadline=$((SECONDS + HB_WARMUP_SECONDS))
  while ((SECONDS < deadline)); do
    if body="$(hb_color_probe "${color}")"; then
      streak=$((streak + 1))
      ((streak >= HB_WARMUP_PROBES)) && { HEALTH_BODY="${body}"; return 0; }
    else
      streak=0; HEALTH_BODY="${body:-no answer}"
    fi
    sleep 0.25
  done
  return 1
}
