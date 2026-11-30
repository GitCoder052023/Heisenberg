# The deploy engine: state, locking, CI gate, images, colours, gates, cutover.
# shellcheck shell=bash
#
# Extracted from a production setup and generalised. The comments keep the
# reasons, because most of them are a bug that already happened once.

# shellcheck source=stack.sh
source "${HB_HOME}/lib/stack.sh"
# shellcheck source=policy.sh
source "${HB_HOME}/lib/policy.sh"
# shellcheck source=incident.sh
source "${HB_HOME}/lib/incident.sh"

DOCKER="${HB_DOCKER_BIN}"
GIT="${HB_GIT_BIN}"

# Exit status of `hb deploy` when the commit's CI has not finished: not a
# failure, just "not deployable yet". The watcher treats it as "try again".
HB_EXIT_CI_PENDING=3

# --- State ----------------------------------------------------------------------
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

# --- Locking --------------------------------------------------------------------
# mkdir is atomic, so it works as a mutex without flock (macOS has none).
# A lock whose holder is dead is stale and is taken over: a deploy killed by a
# reboot once left its lock forever and every later deploy refused to start.
HB_LOCK="${HB_STATE}/deploy.lock"

hb_lock_holder_alive() {
  local pid
  pid="$(cat "${HB_LOCK}/pid" 2>/dev/null || echo '')"
  # No pid yet: the holder is between its mkdir and writing the file. Alive.
  [[ -z "${pid}" ]] && return 0
  kill -0 "${pid}" 2>/dev/null
}

hb_acquire_lock() {
  local waited=0 wait_for="${HB_LOCK_WAIT_SECONDS:-0}"
  mkdir -p "${HB_STATE}"
  until mkdir "${HB_LOCK}" 2>/dev/null; do
    if ! hb_lock_holder_alive; then
      hb_warn "the deploy lock was held by pid $(cat "${HB_LOCK}/pid" 2>/dev/null), which is gone; taking it over"
      rm -rf "${HB_LOCK}"
      continue
    fi
    if ((waited >= wait_for)); then
      hb_fail "another deploy is running (pid $(cat "${HB_LOCK}/pid" 2>/dev/null || echo '?'))"
    fi
    ((waited == 0)) && hb_info "another deploy holds the lock; waiting up to ${wait_for}s"
    sleep 5
    waited=$((waited + 5))
  done
  echo "$$" >"${HB_LOCK}/pid"
}

hb_release_lock() { rm -rf "${HB_LOCK}"; }

hb_deploy_in_progress() { [[ -d "${HB_LOCK}" ]] && hb_lock_holder_alive; }

# --- Compose --------------------------------------------------------------------
# Every compose call goes through here so they all see the same tags.
# COMPOSE_PROFILES keeps the idle colour from starting by accident: a bare
# `up -d` brings up only the colour that is supposed to be live.
_hb_compose() {
  local profiles="$1"; shift
  mkdir -p "${HB_STATE}/budget"
  HB_TAG_BLUE="$(hb_color_tag blue)" \
  HB_TAG_GREEN="$(hb_color_tag green)" \
  COMPOSE_PROFILES="${profiles}" \
    "${DOCKER}" compose -p "${HB_COMPOSE_PROJECT}" -f "${HB_RENDERED}/compose.yml" "$@"
}
hb_compose()       { _hb_compose "$(hb_active_color)" "$@"; }
hb_compose_all()   { _hb_compose "blue,green" "$@"; }
hb_compose_color() { local c="$1"; shift; _hb_compose "${c}" "$@"; }

hb_require_docker() {
  hb_have "${DOCKER}" || hb_fail "docker is not installed (Docker Desktop)"
  "${DOCKER}" info >/dev/null 2>&1 || hb_fail "the Docker daemon is not running. Start it with: open -a Docker"
}

# --- GitHub -----------------------------------------------------------------------
# gh with retries: one API blip used to fail a release that had passed every gate.
hb_gh_retry() {
  local attempts="${HB_GH_ATTEMPTS:-3}" delay="${HB_GH_RETRY_SECONDS:-3}" i out
  for ((i = 1; ; i++)); do
    if out="$("${HB_GH_BIN}" "$@" 2>/dev/null)"; then
      printf '%s' "${out}"
      return 0
    fi
    ((i >= attempts)) && return 1
    sleep "$((delay * i))"
  done
}

# Sets CI_STATE (success | failure | pending | unknown) and CI_URL for a commit,
# from the newest run of the HB_CI_CHECK_NAME check that was not cancelled or
# skipped. A cancelled run says nothing about the commit (a newer push
# superseded it), so it must not hide a result the commit already has.
hb_ci_check_state() {
  local sha="$1" line status conclusion url
  CI_STATE="unknown"; CI_URL=""
  if ! line="$(hb_gh_retry api "repos/${HB_GITHUB_REPO}/commits/${sha}/check-runs?per_page=100" \
      --jq "[.check_runs[] | select(.name == \"${HB_CI_CHECK_NAME}\" and .conclusion != \"cancelled\" and .conclusion != \"skipped\")] | sort_by(.started_at) | last | if . == null then \"\" else [.status, (.conclusion // \"\"), .html_url] | @tsv end")"; then
    return 0
  fi
  line="$(head -1 <<<"${line}")"
  if [[ -z "${line}" ]]; then CI_STATE="pending"; return 0; fi
  IFS=$'\t' read -r status conclusion url <<<"${line}"
  CI_URL="${url}"
  if [[ "${status}" != "completed" ]]; then CI_STATE="pending"
  elif [[ "${conclusion}" == "success" ]]; then CI_STATE="success"
  else CI_STATE="failure"; fi
}

# --- Source checkout ----------------------------------------------------------------
hb_ensure_checkout() {
  if [[ -d "${HB_REPO}/.git" ]]; then return 0; fi
  [[ -n "${HB_GIT_URL}" ]] || hb_fail "HB_GIT_URL is not set; there is nothing to deploy from"
  hb_info "cloning ${HB_GIT_URL} into ${HB_REPO}"
  mkdir -p "$(dirname "${HB_REPO}")"
  "${GIT}" clone --quiet "${HB_GIT_URL}" "${HB_REPO}" 2>&1 | hb_indent
  [[ -d "${HB_REPO}/.git" ]] || hb_fail "could not clone ${HB_GIT_URL}"
}

# Prints the full sha a ref resolves to (remote branch first), or fails.
hb_resolve_ref() {
  local ref="$1" candidate sha
  for candidate in "origin/${ref}" "${ref}"; do
    if sha="$("${GIT}" -C "${HB_REPO}" rev-parse --verify --quiet "${candidate}^{commit}")"; then
      printf '%s' "${sha}"
      return 0
    fi
  done
  return 1
}

# --- Images ---------------------------------------------------------------------------
# Every image carries the commit it was built from. A tag alone proves nothing:
# the question a deploy must answer is "were these bytes built from this
# commit", and only the image's own label can say so.
HB_LABEL_COMMIT="${HB_LABEL_PREFIX}.commit"
HB_LABEL_BUILT_BY="${HB_LABEL_PREFIX}.built-by"
HB_LABEL_CI_RUN="${HB_LABEL_PREFIX}.ci-run"

hb_image_exists() { "${DOCKER}" image inspect "${HB_IMAGE_NAME}:$1" >/dev/null 2>&1; }
hb_image_label()  { "${DOCKER}" image inspect --format "{{ index .Config.Labels \"$2\" }}" "${HB_IMAGE_NAME}:$1" 2>/dev/null || true; }

# True when image tag $1 was built from commit $2. This is what lets a deploy
# ship the exact artifact CI tested (built on this same Docker daemon by a
# self-hosted runner) instead of a second build of the same source.
hb_image_built_from() {
  [[ -n "$2" ]] || return 1
  hb_image_exists "$1" || return 1
  [[ "$(hb_image_label "$1" "${HB_LABEL_COMMIT}")" == "$2" ]]
}

hb_build_image() {   # tag sha log
  local tag="$1" sha="$2" log="$3"
  "${DOCKER}" build --pull \
    --file "${HB_REPO}/${HB_DOCKERFILE}" \
    --label "${HB_LABEL_COMMIT}=${sha}" \
    --label "${HB_LABEL_BUILT_BY}=hb deploy on $(hostname -s 2>/dev/null || echo host)" \
    --tag "${HB_IMAGE_NAME}:${tag}" \
    "${HB_REPO}/${HB_BUILD_CONTEXT}" >"${log}" 2>&1
}

# Keeps the newest HB_IMAGE_KEEP images, and always the live, previous and
# last-good ones, so a rollback always has somewhere to land.
hb_prune_images() {
  local protected all tag n=0
  protected="$(printf '%s\n%s\n%s\n%s\n%s\n' "$(hb_current_tag)" "$(hb_previous_tag)" \
    "$(hb_last_good_tag)" "$(hb_color_tag blue)" "$(hb_color_tag green)" | grep -v '^$' || true)"
  all="$("${DOCKER}" images --format '{{.Tag}}' "${HB_IMAGE_NAME}" 2>/dev/null | grep -v '^<none>$' || true)"
  [[ -n "${all}" ]] || return 0
  while IFS= read -r tag; do
    [[ -n "${tag}" ]] || continue
    n=$((n + 1))
    ((n <= HB_IMAGE_KEEP)) && continue
    grep -qx "${tag}" <<<"${protected}" && continue
    "${DOCKER}" image rm "${HB_IMAGE_NAME}:${tag}" >/dev/null 2>&1 || true
    hb_info "pruned ${HB_IMAGE_NAME}:${tag}"
  done <<<"${all}"
}

# --- Probing a colour -------------------------------------------------------------------
# A colour is asked directly, inside the compose network, before it gets any
# traffic. Nothing is published to do it. The probe is a small long-lived
# container on the edge network (the gateway image, for its busybox wget), so
# it works on the very first deploy when no gateway exists yet, and needs
# nothing from the app's image.
HB_PROBE_NAME="${HB_COMPOSE_PROJECT}-probe"

hb_probe_start() {
  "${DOCKER}" rm -f "${HB_PROBE_NAME}" >/dev/null 2>&1 || true
  "${DOCKER}" run -d --rm --name "${HB_PROBE_NAME}" \
    --network "${HB_COMPOSE_PROJECT}_edge" \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 32m --pids-limit 32 \
    --label "${HB_LABEL_PREFIX}.app=${HB_APP_NAME}" --label "${HB_LABEL_PREFIX}.role=probe" \
    --entrypoint sleep "${HB_NGINX_IMAGE}" 3600 >/dev/null
}

hb_probe_stop() { "${DOCKER}" rm -f "${HB_PROBE_NAME}" >/dev/null 2>&1 || true; }

# Prints the readiness body; fails unless the answer is 2xx (busybox wget exits
# non-zero otherwise) and matches HB_READY_MATCH when that is set.
hb_color_probe() {
  local body
  body="$("${DOCKER}" exec "${HB_PROBE_NAME}" wget -q -O - -T 3 \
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

# --- Colours ----------------------------------------------------------------------------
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

_hb_nginx() { hb_compose_all exec -T nginx nginx -c /etc/nginx/heisenberg/nginx.conf "$@"; }

# Moves traffic to a colour with a validated reload. If nginx refuses the new
# config, the config on disk is put back to what is serving, so the next
# restart cannot pick up a half-made change.
hb_point_gateway_at() {
  local color="$1" serving
  serving="$(hb_active_color)"
  hb_render_gateway "$(hb_color_upstream "${color}")"
  if hb_gateway_running; then
    if ! _hb_nginx -t 2>&1 | hb_indent || ! _hb_nginx -s reload 2>&1 | hb_indent; then
      hb_warn "the gateway refused the configuration for ${color}; nothing changed"
      hb_render_gateway "$(hb_color_upstream "${serving}")"
      return 1
    fi
  else
    hb_info "starting the gateway on ${color}"
    if ! hb_compose_color "${color}" up -d nginx 2>&1 | hb_indent; then
      hb_render_gateway "$(hb_color_upstream "${serving}")"
      return 1
    fi
  fi
  hb_set_active_color "${color}"
}

# --- Gates after cutover ---------------------------------------------------------------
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
    SMOKE_OUTPUT+=$'\n'"${out}"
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
  restarts_before="$("${DOCKER}" inspect -f '{{.RestartCount}}' "${id}" 2>/dev/null || echo 0)"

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
  restarts_after="$("${DOCKER}" inspect -f '{{.RestartCount}}' "${id}" 2>/dev/null || echo 0)"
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

# --- Switching to an existing image (rollback, revert) ------------------------------------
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
