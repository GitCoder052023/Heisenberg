# The release gates that run after cutover: smoke test, log scan, soak.
# shellcheck shell=bash disable=SC2034
# SC2034 is off for this file: the gates return their reason in SMOKE_OUTPUT, SCAN_PROBLEM and SOAK_PROBLEM.

hb_use state compose probe

HB_SMOKE_URL="http://127.0.0.1:${HB_GATEWAY_PORT}"

# Through the gateway with the public Host header: exactly what the tunnel
# forwards. Always checks the public health route; then HB_SMOKE_CMD if set.
hb_run_smoke() {
  local rc=0 code
  SMOKE_OUTPUT=""
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 \
    -H "Host: ${HB_SERVER_NAME}" -H "X-Forwarded-Proto: https" \
    "${HB_SMOKE_URL}${HB_HEALTH_PATH}" 2>/dev/null || echo 000)"
  if [[ "${code}" != 2* ]]; then
    SMOKE_OUTPUT="GET ${HB_HEALTH_PATH} through the gateway answered ${code}"
    return 1
  fi
  SMOKE_OUTPUT="GET ${HB_HEALTH_PATH} through the gateway: ${code}"
  if [[ -n "${HB_SMOKE_CMD}" ]]; then
    local out
    out="$(HB_SMOKE_URL="${HB_SMOKE_URL}" HB_SMOKE_HOST="${HB_SERVER_NAME}" \
      /bin/bash -c "${HB_SMOKE_CMD}" 2>&1)" || rc=$?
    SMOKE_OUTPUT+=$'\n'"HB_SMOKE_CMD: $([[ ${rc} -eq 0 ]] && echo passed || echo "failed (exit ${rc})")"
    [[ -z "${out}" ]] || SMOKE_OUTPUT+=$'\n'"${out}"
  fi
  return "${rc}"
}

# Reads the logs since a moment for signs of trouble. Sets SCAN_PROBLEM.
#  - the app's own log: HB_CRASH_PATTERN
#  - the gateway's access log: responses with a 5xx status from this colour
hb_scan_logs() {   # since colour
  local since="$1" color="$2" app_log gw_log crashes five_xx
  SCAN_PROBLEM=""
  app_log="$(hb_compose_all logs --no-color --since "${since}" "$(hb_color_service "${color}")" 2>/dev/null || true)"
  crashes="$(grep -E -- "${HB_CRASH_PATTERN}" <<<"${app_log}" | head -20 || true)"
  if [[ -n "${crashes}" ]]; then
    SCAN_PROBLEM="crash signatures in the app log since ${since}:"$'\n'"${crashes}"
    return 1
  fi
  gw_log="$(hb_compose_all logs --no-color --since "${since}" nginx 2>/dev/null || true)"
  five_xx="$(grep -cE '"status":5[0-9]{2},' <<<"${gw_log}" || true)"
  if ((five_xx > HB_SOAK_MAX_5XX)); then
    SCAN_PROBLEM="${five_xx} responses were 5xx since ${since} (allowed: ${HB_SOAK_MAX_5XX}):"$'\n'"$(grep -E '"status":5[0-9]{2},' <<<"${gw_log}" | tail -10)"
    return 1
  fi
  return 0
}

# Watches the new colour for HB_SOAK_SECONDS after it went live: it must keep
# answering ready, not restart, log no crash and serve no 5xx. Synthetic smoke
# traffic is spread across the window, because "no 5xx" over an idle service
# at 2am is a sleep that always passes. Sets SOAK_PROBLEM.
hb_soak() {   # since colour
  local since="$1" color="$2" id restarts_before restarts_after
  SOAK_PROBLEM=""
  id="$(hb_color_container "${color}")"
  restarts_before="$("${HB_DOCKER_BIN}" inspect -f '{{.RestartCount}}' "${id}" 2>/dev/null || echo 0)"

  local probes="${HB_SOAK_PROBES}" done_probes=0 every=0 owed=0 wait due
  ((probes > 0)) && every=$((HB_SOAK_SECONDS / probes))
  ((every > 0)) && owed=${probes}
  local started=${SECONDS} deadline=$((SECONDS + HB_SOAK_SECONDS))
  while ((SECONDS < deadline || done_probes < owed)); do
    if ! hb_color_health_wait "${color}" 5; then
      SOAK_PROBLEM="stopped answering ready during the soak. Last answer: ${HEALTH_BODY}"
      return 1
    fi
    if ((done_probes < owed)) && ((SECONDS - started >= done_probes * every || SECONDS >= deadline)); then
      done_probes=$((done_probes + 1))
      if ! hb_run_smoke; then
        SOAK_PROBLEM="the smoke test failed ${done_probes} probe(s) into the soak:"$'\n'"${SMOKE_OUTPUT}"
        return 1
      fi
    fi
    wait=$((deadline - SECONDS)); ((wait > 5)) && wait=5
    if ((done_probes < owed)); then
      due=$((started + done_probes * every - SECONDS)); ((due < wait)) && wait=${due}
    fi
    ((wait > 0)) && sleep "${wait}"
  done
  restarts_after="$("${HB_DOCKER_BIN}" inspect -f '{{.RestartCount}}' "${id}" 2>/dev/null || echo 0)"
  if [[ "${restarts_after}" != "${restarts_before}" ]]; then
    SOAK_PROBLEM="the app container restarted during the soak (${restarts_before} -> ${restarts_after})"
    return 1
  fi
  if ! hb_scan_logs "${since}" "${color}"; then
    SOAK_PROBLEM="${SCAN_PROBLEM}"
    return 1
  fi
  return 0
}
