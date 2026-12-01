# hb-command: deploy
# hb-summary: Ship a commit with zero downtime, and roll back if it misbehaves
# hb-config:  required
# hb-usage:   hb deploy [REF] [--force] [--no-build] [--skip-ci-gate]
# hb-help:    REF is a branch, tag or commit (default: source.branch). The release
# hb-help:    goes through these gates, in order:
# hb-help:
# hb-help:      policy     the secrets file passes its env policy
# hb-help:      CI         the ci.check check passed on the commit (when required)
# hb-help:      build      the image builds (or CI's tested image is reused)
# hb-help:      health     the new copy answers ready, before it gets traffic
# hb-help:      warm-up    it stays ready for deploy.warmupProbes answers in a row
# hb-help:      cutover    the gateway reloads onto it (a validated reload)
# hb-help:      smoke      the public health route, then deploy.smoke
# hb-help:      soak       deploy.soakSeconds of readiness, smoke probes, no restarts,
# hb-help:                 no crash lines, no 5xx
# hb-help:
# hb-help:    A failure before cutover leaves production untouched. A failure after
# hb-help:    it moves the gateway back onto the old copy, which is still running.
# hb-help:    Either way the release is marked failed (the watcher will not retry
# hb-help:    it) and an incident report is written.
# hb-help:
# hb-help:      --force          redeploy even if live or marked failed
# hb-help:      --no-build       reuse an existing image with this commit's tag
# hb-help:      --skip-ci-gate   deploy without checking CI (an emergency fix)
# hb-help:
# hb-help:    Exit status 3 means CI has not finished for the commit yet.

hb_use policy checkout github images compose probe gateway stack gates release lock incident

cmd_deploy() {
  local ref="${HB_BRANCH}" force=0 no_build=0 skip_ci=0
  while (($#)); do
    case "$1" in
      --force)        force=1 ;;
      --no-build)     no_build=1 ;;
      --skip-ci-gate) skip_ci=1 ;;
      -*)             hb_fail "unknown option: $1 (see: hb help deploy)" ;;
      *)              ref="$1" ;;
    esac
    shift
  done

  hb_step "Preflight"
  hb_require_docker
  hb_require_bin "${HB_GIT_BIN}"
  hb_require_bin curl
  hb_require_policy
  hb_info "secrets file passes its policy"
  hb_ensure_checkout

  hb_acquire_lock
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/hb-deploy.XXXXXX")"
  trap 'hb_probe_stop; hb_release_lock; rm -rf "${WORK}"' EXIT
  trap 'exit 130' INT TERM

  hb_step "Resolving ${ref}"
  "${HB_GIT_BIN}" -C "${HB_REPO}" fetch --prune --quiet origin 2>&1 | hb_indent || hb_warn "fetch failed; using what is already here"
  SHA="$(hb_resolve_ref "${ref}")" || hb_fail "could not resolve '${ref}' to a commit in ${HB_REPO}"
  TAG="${SHA:0:12}"
  CURRENT="$(hb_current_tag)"
  # Restored if this release is reverted, so a later `hb rollback` still knows
  # the release before the one that is serving.
  ORIG_PREVIOUS="$(hb_previous_tag)"
  LIVE_COLOR="$(hb_active_color)"
  CANDIDATE="$(hb_idle_color)"
  hb_info "${ref} -> ${SHA}"
  hb_info "live now: ${CURRENT:-nothing}"

  if [[ "${TAG}" == "${CURRENT}" && "${force}" != "1" ]]; then
    hb_step "Already live"
    hb_info "${TAG} is already serving. --force redeploys it anyway."
    return 0
  fi
  # Never move production backwards: a commit the live release already contains
  # (a slower pipeline finishing after a newer one) is not deployed over it.
  local live_sha; live_sha="$(hb_current_sha)"
  if [[ "${force}" != "1" && -n "${live_sha}" && "${live_sha}" != "${SHA}" ]] \
     && "${HB_GIT_BIN}" -C "${HB_REPO}" merge-base --is-ancestor "${SHA}" "${live_sha}" 2>/dev/null; then
    hb_step "Already live, in a newer release"
    hb_info "${TAG} is part of ${CURRENT}, which is serving. Nothing to do."
    return 0
  fi
  if hb_release_failed "${TAG}"; then
    if [[ "${force}" == "1" ]]; then
      hb_clear_release_failed "${TAG}"
    else
      hb_fail "${TAG} failed its $(cat "${HB_STATE}/failed-releases/${TAG}") gate earlier. Push a fix, or retry it with --force."
    fi
  fi

  CI_URL=""
  if [[ "${skip_ci}" == "1" || "${HB_CI_GATE}" == "off" ]]; then
    hb_step "CI gate skipped"
    [[ "${HB_CI_GATE}" == "off" ]] || hb_warn "deploying ${TAG} without checking CI (--skip-ci-gate)"
  else
    hb_step "CI gate"
    hb_require_bin "${HB_GH_BIN}" "brew install gh && gh auth login"
    hb_ci_check_state "${SHA}"
    hb_info "\"${HB_CI_CHECK_NAME}\" on ${TAG}: ${CI_STATE}${CI_URL:+ (${CI_URL})}"
    case "${CI_STATE}" in
      success) ;;
      pending)
        hb_warn "CI has not finished for ${TAG}; not deploying yet"
        return "${HB_EXIT_CI_PENDING}" ;;
      failure)
        hb_mark_release_failed "${TAG}" "ci"
        hb_report_incident --stage ci --tag "${TAG}" --sha "${SHA}" --previous "${CURRENT}" \
          --rollback not-needed --problem "The \"${HB_CI_CHECK_NAME}\" check failed on ${SHA}. Production was not touched." \
          ${CI_URL:+--ci-url "${CI_URL}"}
        hb_fail "CI failed for ${TAG}; not deploying" ;;
      *)
        hb_fail "could not read the CI result for ${TAG} from GitHub (is 'gh auth status' signed in?)" ;;
    esac
  fi

  hb_step "Checking out ${TAG}"
  "${HB_GIT_BIN}" -C "${HB_REPO}" checkout --quiet --detach "${SHA}"
  hb_info "$("${HB_GIT_BIN}" -C "${HB_REPO}" log -1 --format='%h %s')"

  hb_step "Rendering the stack"
  hb_render_stack "$(hb_color_upstream "${LIVE_COLOR}")"
  hb_info "compose, gateway$(hb_is_on "${HB_REDIS}" && echo ', redis')$([[ -n "${HB_APP_COMMAND}" ]] && echo ', guard') rendered"

  if [[ "${no_build}" == "1" ]] && hb_image_exists "${TAG}"; then
    hb_step "Build skipped"
    hb_info "reusing ${HB_IMAGE_NAME}:${TAG} (--no-build)"
  elif hb_is_on "${HB_REUSE_TESTED_IMAGE}" && hb_image_built_from "${TAG}" "${SHA}"; then
    hb_step "Using the image CI tested"
    hb_info "${HB_IMAGE_NAME}:${TAG} was built from ${SHA} by $(hb_image_label "${TAG}" "${HB_LABEL_BUILT_BY}")"
  else
    hb_step "Building ${HB_IMAGE_NAME}:${TAG}"
    [[ -f "${HB_REPO}/${HB_DOCKERFILE}" ]] || hb_fail "no ${HB_DOCKERFILE} in the repository (set build.dockerfile)"
    if ! hb_build_image "${TAG}" "${SHA}" "${WORK}/build.log"; then
      tail -40 "${WORK}/build.log" | hb_indent
      hb_mark_release_failed "${TAG}" "build"
      hb_report_incident --stage build --tag "${TAG}" --sha "${SHA}" --previous "${CURRENT}" \
        --rollback not-needed --problem "docker build failed for ${SHA}. Production was not touched." \
        --logs "${WORK}/build.log" ${CI_URL:+--ci-url "${CI_URL}"}
      hb_fail "the image for ${TAG} failed to build; production is unchanged"
    fi
    tail -3 "${WORK}/build.log" | hb_indent
  fi
  hb_image_exists "${TAG}" || hb_fail "${HB_IMAGE_NAME}:${TAG} was not produced"

  hb_step "Starting ${TAG} as ${CANDIDATE} (no traffic yet)"
  hb_stop_color "${CANDIDATE}"
  hb_start_color "${CANDIDATE}" "${TAG}"
  hb_probe_start

  hb_step "Health"
  if ! hb_color_health_wait "${CANDIDATE}"; then
    _deploy_revert health "The new release did not answer ready on ${HB_READY_PATH} within ${HB_HEALTH_ATTEMPTS}s. It never took traffic.
Last answer: ${HEALTH_BODY}"
  fi
  hb_info "app-${CANDIDATE} answers ready"

  hb_step "Warm-up"
  if ! hb_color_warm_up "${CANDIDATE}"; then
    _deploy_revert warm-up "The new release answered ready once but not ${HB_WARMUP_PROBES} times in a row within ${HB_WARMUP_SECONDS}s. It never took traffic.
Last answer: ${HEALTH_BODY}"
  fi
  hb_info "${HB_WARMUP_PROBES} ready answers in a row"

  hb_step "Cutover: ${LIVE_COLOR} -> ${CANDIDATE}"
  [[ -n "${CURRENT}" ]] && _hb_state_write previous-tag "${CURRENT}"
  if ! hb_point_gateway_at "${CANDIDATE}"; then
    _deploy_revert cutover "The gateway would not move onto ${TAG}. The previous release never stopped serving."
  fi
  _hb_state_write current-tag "${TAG}"
  LIVE_SINCE="$(hb_now_utc)"
  hb_info "app-${CANDIDATE} is serving; app-${LIVE_COLOR} stays up as the way back"

  hb_step "Smoke test"
  if ! hb_run_smoke; then
    printf '%s\n' "${SMOKE_OUTPUT}" | hb_indent
    _deploy_revert smoke "The smoke test failed against ${TAG}:
${SMOKE_OUTPUT}"
  fi
  printf '%s\n' "${SMOKE_OUTPUT}" | tail -1 | hb_indent

  hb_step "Soak (${HB_SOAK_SECONDS}s)"
  if ! hb_soak "${LIVE_SINCE}" "${CANDIDATE}"; then
    hb_warn "${SOAK_PROBLEM}"
    _deploy_revert soak "${SOAK_PROBLEM}"
  fi
  hb_info "ready throughout, no restarts, no crash lines, no 5xx"
  hb_probe_stop

  _hb_state_write last-good-tag "${TAG}"
  _hb_state_write current-sha "${SHA}"
  _hb_state_write deployed-at "$(hb_now_utc)"

  hb_step "Standing down ${LIVE_COLOR}"
  if [[ "${LIVE_COLOR}" != "${CANDIDATE}" ]] && hb_color_running "${LIVE_COLOR}"; then
    hb_stop_color "${LIVE_COLOR}"
    hb_info "app-${LIVE_COLOR} stopped; ${CURRENT:-its image} stays on disk for a rollback"
  else
    hb_info "nothing to stand down"
  fi

  hb_step "Pruning old images"
  hb_prune_images

  hb_step "Deployed"
  hb_info "live     ${HB_IMAGE_NAME}:${TAG} as app-${CANDIDATE}"
  hb_info "commit   $("${HB_GIT_BIN}" -C "${HB_REPO}" log -1 --format='%h %s')"
  hb_info "public   https://${HB_SERVER_NAME}${HB_HEALTH_PATH}"
  hb_hint "roll back: hb rollback"
}

# A gate failed. Before cutover the old colour never stopped serving: stop the
# candidate and report. After cutover, move the gateway back onto the last
# good release (normally still running as the other colour), then report.
_deploy_revert() {
  local stage="$1" problem="$2" target rollback="none"
  {
    hb_compose_all logs --no-color --tail 300 "$(hb_color_service "${CANDIDATE}")" 2>&1 || true
    echo; echo "--- gateway (last 60 lines) ---"
    hb_compose_all logs --no-color --tail 60 nginx 2>&1 || true
  } >"${WORK}/failed-release.log"
  hb_probe_stop

  if [[ "$(hb_active_color)" == "${LIVE_COLOR}" ]]; then
    hb_step "Nothing to revert"
    hb_info "${CURRENT:-nothing} kept serving throughout; ${TAG} never took a request"
    hb_stop_color "${CANDIDATE}"
    hb_mark_release_failed "${TAG}" "${stage}"
    hb_report_incident --stage "${stage}" --tag "${TAG}" --sha "${SHA}" --previous "${CURRENT}" \
      --rollback not-needed --problem "${problem}" --logs "${WORK}/failed-release.log" ${CI_URL:+--ci-url "${CI_URL}"}
    hb_fail "${TAG} failed at the ${stage} gate; production was not touched"
  fi

  target="$(hb_last_good_tag)"
  if [[ -z "${target}" || "${target}" == "${TAG}" ]] || ! hb_image_exists "${target}"; then
    target="${CURRENT}"
  fi
  if [[ -n "${target}" && "${target}" != "${TAG}" ]] && hb_image_exists "${target}"; then
    hb_step "Reverting to ${target}"
    if hb_switch_to_tag "${target}" && hb_run_smoke; then
      rollback="healthy"
      hb_info "back on ${target}, and it passes the smoke test"
    else
      rollback="unhealthy"
      hb_warn "the revert to ${target} is NOT healthy; production may be down"
      hb_hint "hb logs app; hb status"
    fi
  else
    target=""
    hb_warn "there is no earlier release to go back to; ${TAG} stays in place"
  fi
  if [[ "${rollback}" == "healthy" && "${target}" == "${CURRENT}" ]]; then
    _hb_state_write previous-tag "${ORIG_PREVIOUS}"
  fi
  hb_mark_release_failed "${TAG}" "${stage}"
  hb_report_incident --stage "${stage}" --tag "${TAG}" --sha "${SHA}" --previous "${CURRENT}" \
    --rollback "${rollback}" --rolled-back-to "${target}" --problem "${problem}" \
    --logs "${WORK}/failed-release.log" ${CI_URL:+--ci-url "${CI_URL}"}
  hb_fail "${TAG} failed at the ${stage} gate"
}
