# GitHub: the CI gate. Read-only calls through the gh CLI.
# shellcheck shell=bash disable=SC2034
# SC2034 is off for this file: hb_ci_check_state returns its answer in CI_STATE and CI_URL, read by its callers.

# Exit status of `hb deploy` when the commit's CI has not finished: not a
# failure, just "not deployable yet". The watcher treats it as "try again".
HB_EXIT_CI_PENDING=3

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
