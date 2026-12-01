# hb-command: runners
# hb-summary: On-demand GitHub Actions runners on this machine (optional)
# hb-config:  required
# hb-usage:   hb runners status | up | down | autoscale | logs [N] | build | macos install|uninstall|status
# hb-help:    Self-hosted runners for source.githubRepo that exist only while CI needs
# hb-help:    them. Turn the module on with runners.enabled; hb watch then runs
# hb-help:    `autoscale` every poll, so nobody starts or stops them by hand.
# hb-help:
# hb-help:      status     the runners, how GitHub sees them, and the host's free disk
# hb-help:      up         register and start runners.count Linux runners now
# hb-help:      down       stop them (and the macOS runner), and drop registrations
# hb-help:                 GitHub still lists as offline
# hb-help:      autoscale  one decision: start them when a run is queued or in
# hb-help:                 progress, stop them runners.idleMinutes after the last
# hb-help:                 one, change nothing when GitHub does not answer
# hb-help:      logs [N]   follow Linux runner N's log (default 1)
# hb-help:      build      rebuild the runner image (up does it when the sources change)
# hb-help:      macos ...  the native macOS runner (runners.macos.enabled; macOS
# hb-help:                 only): install it once; autoscale starts and stops it
# hb-help:                 with the others
# hb-help:
# hb-help:    Before every job the runner refuses it -- failing it, never skipping it --
# hb-help:    when the disk is low or production stays unhealthy, and waits (bounded)
# hb-help:    for a deploy holding the deploy lock. See ci-runner/README.md.

hb_use runners

cmd_runners() {
  local sub="${1:-status}"
  (($#)) && shift
  case "${sub}" in
    status)    _runners_status ;;
    up)
      [[ "${HB_RUNNERS}" == "on" ]] || hb_fail "CI runners are off. Set runners.enabled to true in heisenberg.json first (see: hb help runners)."
      hb_runners_up
      [[ "${HB_RUNNERS_MACOS}" == "on" ]] && hb_runners_macos_installed && hb_runners_macos start >/dev/null
      hb_hint "autoscale stops them ${HB_RUNNERS_IDLE_MINUTES}m after the last run, when hb watch is running"
      ;;
    down)
      hb_step "Stopping the CI runners"
      hb_runners_down
      ;;
    autoscale)
      [[ -n "${HB_GITHUB_REPO}" || "${HB_RUNNERS}" != "on" ]] || hb_fail "no GitHub repository configured"
      hb_runners_autoscale
      ;;
    logs)
      local n="${1:-1}"
      [[ "${n}" =~ ^[1-9][0-9]*$ ]] || hb_fail "usage: hb runners logs [N]"
      exec "${HB_DOCKER_BIN}" logs --tail 100 -f "$(hb_runners_container "${n}")"
      ;;
    build)     hb_runners_build ;;
    macos)
      hb_runners_require_macos
      case "${1:-}" in
        install)
          [[ "${HB_RUNNERS_MACOS}" == "on" ]] || hb_fail "set runners.macos.enabled (and runners.enabled) to true in heisenberg.json first"
          hb_runners_macos_install ;;
        uninstall) hb_runners_macos_uninstall ;;
        status)    hb_runners_macos status ;;
        *)         hb_fail "usage: hb runners macos install | uninstall | status" ;;
      esac
      ;;
    *) hb_fail "usage: hb runners status | up | down | autoscale | logs [N] | build | macos ..." ;;
  esac
}

_runners_status() {
  hb_step "CI runners (HB_RUNNERS=${HB_RUNNERS})"
  hb_info "repository: ${HB_GITHUB_REPO:-none}"
  hb_info "linux:      ${HB_RUNNERS_COUNT} x ${HB_RUNNERS_MEMORY} / ${HB_RUNNERS_CPUS} CPUs, labels ${HB_RUNNERS_LABELS}"
  local running
  running="$(hb_runners_running)"
  if [[ -n "${running}" ]]; then
    "${HB_DOCKER_BIN}" ps --format '{{.Names}}  {{.Status}}' 2>/dev/null | grep -E "^${HB_RUNNER_CONTAINER}-[0-9]+ " | hb_indent || true
    # shellcheck disable=SC2046
    "${HB_DOCKER_BIN}" stats --no-stream --format '{{.Name}}  {{.MemUsage}}  {{.CPUPerc}}' $(echo "${running}") 2>/dev/null | hb_indent || true
  else
    hb_info "none running (autoscale starts them when a run is queued)"
  fi
  if [[ "${HB_RUNNERS_MACOS}" == "on" ]]; then
    if ! hb_runners_macos_installed; then hb_info "macos:      not installed (hb runners macos install)"
    elif hb_runners_macos_running; then hb_info "macos:      running ($(hb_runners_macos_name))"
    else hb_info "macos:      stopped ($(hb_runners_macos_name))"; fi
  fi
  local since
  since="$(cat "${HB_RUNNER_IDLE_FILE}" 2>/dev/null || true)"
  [[ "${since}" =~ ^[0-9]+$ ]] && hb_info "idle for $((($(date +%s) - since) / 60))m (stopped at ${HB_RUNNERS_IDLE_MINUTES}m)"

  if [[ -n "${HB_GITHUB_REPO}" ]] && hb_have "${HB_GH_BIN}"; then
    hb_step "As GitHub sees them"
    local list
    if list="$(hb_gh_retry api "repos/${HB_GITHUB_REPO}/actions/runners?per_page=100" \
        --jq ".runners[] | select(.name | startswith(\"${HB_RUNNERS_NAME}-\")) | \"\(.name)  \(.status)  busy=\(.busy)  [\([.labels[].name] | join(\",\"))]\"")"; then
      if [[ -n "${list}" ]]; then printf '%s\n' "${list}" | hb_indent; else hb_info "no runners registered"; fi
    else
      hb_info "could not read the runner list"
    fi
    local active; active="$(hb_runners_active_runs)"
    hb_info "runs queued or in progress: ${active:-unknown}"
  fi

  hb_step "Host"
  local kb
  kb="$(hb_free_kb "${HB_STATE}")"
  [[ "${kb}" =~ ^[0-9]+$ ]] && hb_info "free disk: $((kb / 1024 / 1024)) GiB (jobs are refused under ${HB_RUNNERS_MIN_FREE_GB} GiB)"
  return 0
}
