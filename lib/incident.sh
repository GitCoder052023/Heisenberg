# Incident reports: a failed release always leaves a written record.
# shellcheck shell=bash
#
# Every report is written to $HB_STATE/incidents/ first. With HB_INCIDENTS=github
# it is also opened as a GitHub issue; if GitHub cannot be reached the report
# waits in incidents/pending/ and the watcher sends it on a later poll, so a
# failure during a GitHub outage is not lost.

HB_INCIDENT_DIR="${HB_STATE}/incidents"

# hb_report_incident --stage S --tag T [--sha X] [--previous P] [--rollback R]
#                    [--rolled-back-to T2] [--problem TEXT] [--logs FILE] [--ci-url U]
hb_report_incident() {
  local stage="" tag="" sha="" previous="" rollback="" rolled_to="" problem="" logs="" ci_url=""
  while (($#)); do
    case "$1" in
      --stage) stage="$2" ;; --tag) tag="$2" ;; --sha) sha="$2" ;;
      --previous) previous="$2" ;; --rollback) rollback="$2" ;;
      --rolled-back-to) rolled_to="$2" ;; --problem) problem="$2" ;;
      --logs) logs="$2" ;; --ci-url) ci_url="$2" ;;
      *) hb_warn "hb_report_incident: unknown argument $1"; return 1 ;;
    esac
    shift 2
  done

  mkdir -p "${HB_INCIDENT_DIR}/pending"
  local stamp file title
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  file="${HB_INCIDENT_DIR}/${stamp}-${stage}-${tag:-none}.md"
  title="[${HB_APP_NAME}] release ${tag:-?} failed at ${stage}"
  case "${rollback}" in
    healthy)     title+=" -- rolled back to ${rolled_to}" ;;
    unhealthy)   title="[${HB_APP_NAME}] PRODUCTION DOWN: ${tag:-?} failed at ${stage} and the rollback is unhealthy" ;;
    not-needed)  title+=" -- production untouched" ;;
  esac

  {
    echo "# ${title}"
    echo
    echo "| | |"
    echo "| --- | --- |"
    echo "| App | \`${HB_APP_NAME}\` (${HB_SERVER_NAME}) |"
    echo "| Stage | \`${stage}\` |"
    echo "| Release | \`${tag:-?}\`${sha:+ (\`${sha}\`)} |"
    echo "| Previously live | \`${previous:-nothing}\` |"
    [[ -n "${rollback}" ]] && echo "| Rollback | ${rollback}${rolled_to:+ to \`${rolled_to}\`} |"
    [[ -n "${ci_url}" ]] && echo "| CI | ${ci_url} |"
    echo "| Host | $(hostname -s 2>/dev/null || echo '?') |"
    echo "| When | $(hb_now_utc) |"
    echo
    echo "## What happened"
    echo
    printf '%s\n' "${problem:-No detail recorded.}"
    if [[ -n "${logs}" && -f "${logs}" ]]; then
      echo
      echo "## Logs (last 150 lines)"
      echo
      echo '```'
      # Never ship secrets into an issue: mask anything that looks like one.
      tail -150 "${logs}" | hb_redact
      echo '```'
    fi
    echo
    echo "---"
    echo "Filed by Heisenberg (\`hb\`). Retry a fixed commit with \`hb deploy\`; retry this one with \`hb deploy ${tag} --force\`."
  } >"${file}"
  hb_info "incident written to ${file}"

  if [[ "${HB_INCIDENTS}" == "github" ]]; then
    printf '%s\n' "${title}" >"${file}.title"
    cp "${file}" "${file}.title" "${HB_INCIDENT_DIR}/pending/" 2>/dev/null || true
    rm -f "${file}.title"
    hb_flush_incidents
  fi
}

# Masks values that look like credentials: bearer tokens, JWTs, common API key
# shapes, URL passwords, and KEY=value pairs whose key names a secret.
hb_redact() {
  sed -E \
    -e 's/([Bb]earer )[A-Za-z0-9._~+\/=-]{8,}/\1[redacted]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}/[redacted-jwt]/g' \
    -e 's/(sk|pk|rk)_(live|test)_[A-Za-z0-9]{6,}/[redacted-key]/g' \
    -e 's#(://[^:/@[:space:]]+):[^@/[:space:]]+@#\1:[redacted]@#g' \
    -e 's/([A-Za-z0-9_]*(SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY)[A-Za-z0-9_]*[=:][[:space:]]*)[^[:space:],"]+/\1[redacted]/g'
}

# Sends every pending report as a GitHub issue. Safe to call often.
hb_flush_incidents() {
  [[ "${HB_INCIDENTS}" == "github" ]] || return 0
  local pending="${HB_INCIDENT_DIR}/pending" body title labels
  [[ -d "${pending}" ]] || return 0
  for body in "${pending}"/*.md; do
    [[ -f "${body}" ]] || continue
    title="$(cat "${body}.title" 2>/dev/null || head -1 "${body}" | sed 's/^# //')"
    labels="${HB_INCIDENT_LABELS}"
    # Labels that do not exist on the repository make gh refuse the issue;
    # retry without them rather than lose the report.
    if "${HB_GH_BIN}" issue create --repo "${HB_GITHUB_REPO}" --title "${title}" \
         --body-file "${body}" ${labels:+--label "${labels}"} >/dev/null 2>&1 \
       || "${HB_GH_BIN}" issue create --repo "${HB_GITHUB_REPO}" --title "${title}" \
         --body-file "${body}" >/dev/null 2>&1; then
      rm -f "${body}" "${body}.title"
      hb_info "incident filed on ${HB_GITHUB_REPO}: ${title}"
    else
      hb_warn "could not file the incident on GitHub; it stays queued in ${pending}"
      return 0
    fi
  done
}
