# hb-command: watch
# hb-summary: One auto-deploy poll (run by launchd), or pause/resume auto-deploy
# hb-config:  required
# hb-usage:   hb watch [pause | resume]
# hb-help:    Without arguments: one poll. launchd runs it every autoDeploy.intervalSeconds
# hb-help:    seconds once `hb agents install` has been run. A poll:
# hb-help:
# hb-help:      1. sends any incident report still waiting for GitHub
# hb-help:      2. checks the live release's first 15 minutes for trouble
# hb-help:      3. fetches source.branch; if it moved, waits for its CI check (when
# hb-help:         ci.required), lets pushes settle for autoDeploy.settleSeconds,
# hb-help:         and runs hb deploy on the newest commit.
# hb-help:
# hb-help:    A commit marked failed is not retried. Failures reach you as incident
# hb-help:    reports; the watcher never pages you for "still waiting".
# hb-help:
# hb-help:      pause    stop deploying pushes until resume (deploys by hand still work)
# hb-help:      resume
# hb-help:
# hb-help:    With runners.enabled, every poll (paused or not) also runs
# hb-help:    `hb runners autoscale` first.

hb_use state lock compose checkout github gates incident

_log() { printf '[%s] %s\n' "$(hb_now_utc)" "$*"; }
_log_lines() { while IFS= read -r l; do [[ -n "${l}" ]] && _log "${l# *}"; done; return 0; }

HB_POST_RELEASE_MINUTES="${HB_POST_RELEASE_MINUTES:-15}"

# Past the soak window a release has served real traffic, so trouble in its
# first minutes is reported rather than rolled back automatically: the human
# decides between hb rollback and a fix.
_watch_post_release() {
  local tag deployed marker age
  tag="$(hb_current_tag)"
  deployed="${HB_STATE}/deployed-at"
  [[ -n "${tag}" && -f "${deployed}" ]] || return 0
  marker="${HB_STATE}/post-release-checked-${tag}"
  [[ -f "${marker}" ]] && return 0
  age="$(hb_file_age "${deployed}")"
  if ((age > HB_POST_RELEASE_MINUTES * 60)); then
    : >"${marker}"
    _log "post-release: ${tag} came through its first ${HB_POST_RELEASE_MINUTES}m clean"
    return 0
  fi
  hb_scan_logs "$(cat "${deployed}")" "$(hb_active_color)" && return 0
  : >"${marker}"
  _log "post-release: ${tag} is in trouble $((age / 60))m after going live"
  hb_report_incident --stage post-release --tag "${tag}" --sha "$(hb_current_sha)" \
    --previous "$(hb_previous_tag)" --rollback not-needed \
    --problem "${tag} passed every gate, then went wrong within ${HB_POST_RELEASE_MINUTES} minutes of going live:
${SCAN_PROBLEM}

It is STILL LIVE: past the soak it has served real traffic, so it was not rolled back automatically. Decide: hb rollback, or fix forward." 2>&1 | _log_lines
}

cmd_watch() {
  case "${1:-}" in
    pause)
      mkdir -p "${HB_STATE}"
      date -u +"since %Y-%m-%dT%H:%M:%SZ" >"${HB_STATE}/autodeploy-paused"
      echo "auto-deploy paused: pushes to ${HB_BRANCH} will not deploy until 'hb watch resume'"
      return 0 ;;
    resume)
      rm -f "${HB_STATE}/autodeploy-paused"
      echo "auto-deploy resumed"
      return 0 ;;
    "") ;;
    *) hb_fail "unknown argument: $1 (see: hb help watch)" ;;
  esac

  hb_flush_incidents 2>&1 | _log_lines

  # CI runners follow GitHub's queue every poll -- before the checks below, so
  # they still come and go while auto-deploy is paused or offline, which is
  # exactly when someone is pushing a fix and waiting on CI.
  if [[ "${HB_RUNNERS}" == "on" ]]; then
    hb_use runners
    hb_runners_autoscale 2>&1 | _log_lines || true
  fi

  if hb_autodeploy_paused; then _log "paused; skipping"; return 0; fi
  if [[ -f "${HB_STATE}/offline" ]]; then _log "offline (hb pause); skipping"; return 0; fi
  [[ -d "${HB_REPO}/.git" ]] || { _log "no production checkout yet (the first hb deploy makes it); skipping"; return 0; }
  "${HB_DOCKER_BIN}" info >/dev/null 2>&1 || { _log "Docker is not running; skipping"; return 0; }
  hb_deploy_in_progress && { _log "a deploy is running; skipping"; return 0; }

  # A fetch that keeps failing means pushes silently stop deploying; say so once.
  local failing_file="${HB_STATE}/fetch-failing-since"
  if ! "${HB_GIT_BIN}" -C "${HB_REPO}" fetch --prune --quiet origin >/dev/null 2>&1; then
    [[ -f "${failing_file}" ]] || date +%s >"${failing_file}"
    local failing=$((($(date +%s) - $(cat "${failing_file}")) / 60))
    _log "fetch failed (${failing}m so far); skipping"
    if ((failing >= 30)) && [[ ! -f "${failing_file}.reported" ]]; then
      : >"${failing_file}.reported"
      hb_report_incident --stage fetch --tag "$(hb_current_tag)" --rollback not-needed \
        --problem "The production checkout has not been able to fetch ${HB_GIT_URL} for ${failing} minutes, so pushes to ${HB_BRANCH} are not deploying. Check the network and: git -C ${HB_REPO} fetch" 2>&1 | _log_lines
    fi
    return 0
  fi
  rm -f "${failing_file}" "${failing_file}.reported"

  _watch_post_release

  local remote_sha remote_tag
  remote_sha="$("${HB_GIT_BIN}" -C "${HB_REPO}" rev-parse --verify --quiet "origin/${HB_BRANCH}" || true)"
  [[ -n "${remote_sha}" ]] || { _log "origin/${HB_BRANCH} not found; skipping"; return 0; }
  remote_tag="${remote_sha:0:12}"

  if [[ "${remote_tag}" == "$(hb_current_tag)" ]]; then _log "up to date (${remote_tag})"; return 0; fi
  if hb_release_failed "${remote_tag}"; then
    _log "${remote_tag} failed its $(cat "${HB_STATE}/failed-releases/${remote_tag}") gate earlier; staying on $(hb_current_tag). Push a fix, or: hb deploy ${remote_tag} --force"
    return 0
  fi

  if [[ "${HB_CI_GATE}" == "required" ]]; then
    hb_ci_check_state "${remote_sha}"
    local waiting="${HB_STATE}/ci-waiting-${remote_tag}"
    case "${CI_STATE}" in
      success) rm -f "${waiting}" "${waiting}.reported" ;;
      failure)
        _log "CI failed for ${remote_tag}${CI_URL:+ (${CI_URL})}; not deploying"
        hb_mark_release_failed "${remote_tag}" "ci"
        rm -f "${waiting}" "${waiting}.reported"
        hb_report_incident --stage ci --tag "${remote_tag}" --sha "${remote_sha}" --previous "$(hb_current_tag)" \
          --rollback not-needed --problem "The \"${HB_CI_CHECK_NAME}\" check failed on ${remote_sha}. Production was not touched." \
          ${CI_URL:+--ci-url "${CI_URL}"} 2>&1 | _log_lines
        return 0 ;;
      *)
        [[ -f "${waiting}" ]] || date +%s >"${waiting}"
        local waited=$((($(date +%s) - $(cat "${waiting}")) / 60))
        _log "waiting for CI on ${remote_tag} (${CI_STATE}, ${waited}m so far)"
        if ((waited >= HB_CI_MAX_WAIT_MINUTES)) && [[ ! -f "${waiting}.reported" ]]; then
          : >"${waiting}.reported"
          hb_report_incident --stage ci-timeout --tag "${remote_tag}" --sha "${remote_sha}" --previous "$(hb_current_tag)" \
            --rollback not-needed --problem "No \"${HB_CI_CHECK_NAME}\" result on ${remote_sha} after ${waited} minutes (${CI_STATE}). Nothing is marked failed; the watcher keeps waiting and deploys when the check passes." 2>&1 | _log_lines
        fi
        return 0 ;;
    esac
  fi

  _log "new commit ${remote_tag} on ${HB_BRANCH}; settling for ${HB_SETTLE_SECONDS}s"
  sleep "${HB_SETTLE_SECONDS}"
  "${HB_GIT_BIN}" -C "${HB_REPO}" fetch --prune --quiet origin >/dev/null 2>&1 || true
  local settled; settled="$("${HB_GIT_BIN}" -C "${HB_REPO}" rev-parse --verify --quiet "origin/${HB_BRANCH}" || echo "${remote_sha}")"
  [[ "${settled}" != "${remote_sha}" ]] && _log "superseded by ${settled:0:12}"

  _log "deploying ${settled:0:12}"
  local rc=0
  HB_LOCK_WAIT_SECONDS=600 "${HB_HOME}/bin/hb" ${HB_CONFIG_FILE:+--config "${HB_CONFIG_FILE}"} deploy "${settled}" 2>&1 | _log_lines || rc=$?
  case "${rc}" in
    0) _log "deploy of ${settled:0:12} finished" ;;
    "${HB_EXIT_CI_PENDING}") _log "CI not finished for ${settled:0:12}; next poll" ;;
    *) _log "deploy of ${settled:0:12} failed (exit ${rc}); see the incident report" ;;
  esac
  return 0
}
