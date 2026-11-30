# hb-command: rollback
# hb-summary: Go back to the previous release in seconds, without a rebuild
# hb-config:  required
# hb-usage:   hb rollback [TAG]
# hb-help:    Starts the previous release's image (or TAG, any image still on
# hb-help:    disk; see hb status) beside the live one, checks it answers ready,
# hb-help:    moves the gateway onto it and stops the other copy.
# hb-help:
# hb-help:    The release you leave is marked failed, so the auto-deploy watcher
# hb-help:    does not put it straight back. To ship it again later, fix forward
# hb-help:    with a new commit, or run: hb deploy <tag> --force.

hb_use state lock images compose probe gateway stack gates release

cmd_rollback() {
  local target="${1:-}"
  [[ $# -le 1 ]] || hb_fail "usage: hb rollback [TAG]"
  hb_require_docker

  hb_acquire_lock
  trap 'hb_probe_stop; hb_release_lock' EXIT
  trap 'exit 130' INT TERM

  local current; current="$(hb_current_tag)"
  [[ -n "${current}" ]] || hb_fail "nothing is deployed yet"
  if [[ -z "${target}" ]]; then
    target="$(hb_previous_tag)"
    [[ -n "${target}" && "${target}" != "${current}" ]] || target="$(hb_last_good_tag)"
  fi
  [[ -n "${target}" && "${target}" != "${current}" ]] || hb_fail "there is no earlier release to roll back to"
  hb_image_exists "${target}" || hb_fail "${HB_IMAGE_NAME}:${target} is no longer on disk. Images kept: $("${HB_DOCKER_BIN}" images --format '{{.Tag}}' "${HB_IMAGE_NAME}" | tr '\n' ' ')"

  hb_step "Rolling back: ${current} -> ${target}"
  hb_render_stack "$(hb_color_upstream "$(hb_active_color)")"
  if ! hb_switch_to_tag "${target}"; then
    hb_fail "could not bring ${target} up; ${current} is still serving"
  fi

  hb_step "Smoke test"
  if hb_run_smoke; then
    printf '%s\n' "${SMOKE_OUTPUT}" | tail -1 | hb_indent
  else
    hb_warn "the rolled-back release fails the smoke test too; the problem may be outside the app"
    printf '%s\n' "${SMOKE_OUTPUT}" | hb_indent
  fi

  hb_mark_release_failed "${current}" "rolled-back"
  _hb_state_write previous-tag "${current}"
  _hb_state_write last-good-tag "${target}"
  _hb_state_write current-sha "$(hb_image_label "${target}" "${HB_LABEL_COMMIT}")"
  _hb_state_write deployed-at "$(hb_now_utc)"

  hb_step "Rolled back"
  hb_info "live     ${HB_IMAGE_NAME}:${target} as app-$(hb_active_color)"
  hb_info "${current} is marked failed; the watcher will not redeploy it"
  hb_hint "ship it again on purpose with: hb deploy ${current} --force"
}
