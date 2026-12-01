# hb-command: status
# hb-summary: What is live, is it healthy, and does it match git
# hb-config:  required
# hb-usage:   hb status [--public]
# hb-help:    Read-only. --public also fetches https://<domain><app.healthPath>
# hb-help:    through Cloudflare, end to end.

hb_use state lock compose host

_row() { printf '  %-16s %s\n' "$1" "$2"; }

cmd_status() {
  local public=0
  case "${1:-}" in --public) public=1 ;; "") ;; *) hb_fail "unknown option: $1" ;; esac

  printf '%s%s%s  %s\n\n' "${HB_BOLD}" "${HB_APP_NAME}" "${HB_RESET}" "${HB_SERVER_NAME}"
  local current; current="$(hb_current_tag)"
  _row "live" "${current:-nothing deployed}${current:+ as app-$(hb_active_color)}"
  [[ -n "${current}" ]] && _row "commit" "$(hb_current_sha)"
  [[ -f "${HB_STATE}/deployed-at" ]] && _row "since" "$(cat "${HB_STATE}/deployed-at")"
  _row "previous" "$(hb_previous_tag)"
  _row "last good" "$(hb_last_good_tag)"

  if [[ -d "${HB_REPO}/.git" ]]; then
    local remote; remote="$("${HB_GIT_BIN}" -C "${HB_REPO}" rev-parse --verify --quiet "origin/${HB_BRANCH}" 2>/dev/null || true)"
    if [[ -n "${remote}" && -n "${current}" ]]; then
      if [[ "${remote:0:12}" == "${current}" ]]; then
        _row "${HB_BRANCH}" "matches what is live (as of the last fetch)"
      else
        _row "${HB_BRANCH}" "at ${remote:0:12}, live is ${current} (as of the last fetch)"
      fi
    fi
  fi

  if hb_autodeploy_paused; then _row "auto-deploy" "PAUSED ($(cat "${HB_STATE}/autodeploy-paused"))"; else _row "auto-deploy" "on"; fi
  if hb_deploy_in_progress; then _row "deploying" "yes (pid $(cat "${HB_LOCK}/pid" 2>/dev/null))"; fi
  local f
  for f in "${HB_STATE}/failed-releases"/*; do
    [[ -f "${f}" ]] || continue
    _row "failed" "$(basename "${f}") at $(cat "${f}")"
  done
  if [[ -d "${HB_STATE}/incidents/pending" ]] && ls "${HB_STATE}/incidents/pending"/*.md >/dev/null 2>&1; then
    _row "incidents" "$(ls "${HB_STATE}/incidents/pending"/*.md | wc -l | tr -d ' ') waiting to be filed on GitHub"
  fi

  echo
  if ! "${HB_DOCKER_BIN}" info >/dev/null 2>&1; then
    _row "docker" "NOT RUNNING ($(hb_docker_start_hint))"
    return 1
  fi
  if [[ -f "${HB_RENDERED}/compose.yml" ]]; then
    hb_compose_all ps --format 'table {{.Service}}\t{{.Status}}\t{{.Image}}' 2>/dev/null | hb_indent
  fi

  echo
  local ready code
  # curl prints 000 itself when it cannot connect; || true only keeps set -e quiet.
  ready="$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${HB_ADMIN_PORT}${HB_READY_PATH}" 2>/dev/null || true)"
  _row "ready (local)" "${ready:-000}"
  if ((public)); then
    code="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "https://${HB_SERVER_NAME}${HB_HEALTH_PATH}" 2>/dev/null || true)"
    _row "public" "https://${HB_SERVER_NAME}${HB_HEALTH_PATH} -> ${code:-000}"
  fi
  [[ "${ready}" == 2* || -z "${current}" ]]
}
