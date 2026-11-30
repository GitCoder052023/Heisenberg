# The deploy library's logic, without Docker: locking, state, pruning,
# redaction, incidents and the watcher's pause.

_load() {   # extra config lines
  write_config "$@"
  source "${HB_HOME}/lib/core.sh"
  source "${HB_HOME}/lib/config.sh"
  hb_load_config "${WORK}/heisenberg.env"
  source "${HB_HOME}/lib/deploy.sh"
  mkdir -p "${HB_STATE}"
}

test_lock_is_exclusive() {
  _load
  hb_acquire_lock
  assert_eq "$$" "$(cat "${HB_STATE}/deploy.lock/pid")"
  run bash -c "source '${HB_HOME}/lib/core.sh'; source '${HB_HOME}/lib/config.sh'; hb_load_config '${WORK}/heisenberg.env'; source '${HB_HOME}/lib/deploy.sh'; hb_acquire_lock"
  assert_rc 1
  assert_contains "${OUT}" "another deploy is running"
  hb_release_lock
  [[ ! -d "${HB_STATE}/deploy.lock" ]] || _hb_t_fail "lock not released"
}

test_stale_lock_is_taken_over() {
  _load
  mkdir -p "${HB_STATE}/deploy.lock"
  echo 999999 >"${HB_STATE}/deploy.lock/pid"   # no such process
  run hb_acquire_lock
  assert_rc 0
  assert_contains "${OUT}" "which is gone; taking it over"
}

test_deploy_in_progress_ignores_stale_locks() {
  _load
  mkdir -p "${HB_STATE}/deploy.lock"; echo 999999 >"${HB_STATE}/deploy.lock/pid"
  if hb_deploy_in_progress; then _hb_t_fail "a dead holder is not a deploy in progress"; fi
  echo "$$" >"${HB_STATE}/deploy.lock/pid"
  hb_deploy_in_progress || _hb_t_fail "a live holder is a deploy in progress"
}

test_colours_flip() {
  _load
  assert_eq "blue" "$(hb_active_color)"
  assert_eq "green" "$(hb_idle_color)"
  hb_set_active_color green
  assert_eq "green" "$(hb_active_color)"
  assert_eq "blue" "$(hb_idle_color)"
  echo "nonsense" >"${HB_STATE}/active-color"
  assert_eq "blue" "$(hb_active_color)" "garbage state must fall back to blue"
}

test_failed_release_markers() {
  _load
  hb_release_failed abc && _hb_t_fail "nothing is failed yet"
  hb_mark_release_failed abc soak
  hb_release_failed abc || _hb_t_fail "abc should be failed"
  assert_eq "soak" "$(cat "${HB_STATE}/failed-releases/abc")"
  hb_clear_release_failed abc
  hb_release_failed abc && _hb_t_fail "abc should be cleared"
  return 0
}

test_prune_keeps_recent_and_protected_images() {
  _load "HB_IMAGE_KEEP=2"
  # Newest first, as `docker images` lists them.
  stub_recording docker 'case "$1" in images) printf "%s\n" t6 t5 t4 t3 t2 t1 ;; esac'
  _hb_state_write current-tag t6
  _hb_state_write previous-tag t3
  _hb_state_write last-good-tag t1
  hb_set_color_tag blue t4
  DOCKER=docker hb_prune_images >/dev/null
  local removed; removed="$(calls docker | sed -n 's/^image rm demo://p' | sort | tr '\n' ' ')"
  assert_eq "t2 " "${removed}" "only t2 is neither recent nor protected"
}

test_redaction() {
  _load
  local out
  out="$(printf '%s\n' \
    'Authorization: Bearer abcdefghijklmnopqrstuvwxyz' \
    'token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.c2lnbmF0dXJl' \
    "key sk_""live_51Habcdefghijkl" \
    'postgres://user:hunter2@db.example.com/x' \
    'DATABASE_PASSWORD=supersecret' \
    'API_KEY: k-12345' \
    'harmless line stays' | hb_redact)"
  assert_not_contains "${out}" "abcdefghijklmnopqrstuvwxyz"
  assert_not_contains "${out}" "eyJzdWIiOiIxMjMifQ"
  assert_not_contains "${out}" "sk_live_51H"
  assert_not_contains "${out}" "hunter2"
  assert_not_contains "${out}" "supersecret"
  assert_not_contains "${out}" "k-12345"
  assert_contains "${out}" "harmless line stays"
  assert_contains "${out}" "postgres://user:[redacted]@db.example.com/x"
}

test_incident_is_written_and_redacted() {
  _load
  printf 'boot\nSESSION_SECRET=topsecretvalue\nFATAL boom\n' >"${WORK}/logs.txt"
  hb_report_incident --stage soak --tag abc123 --sha abc123full --previous old1 \
    --rollback healthy --rolled-back-to old1 --problem "it crashed" --logs "${WORK}/logs.txt" >/dev/null
  local f; f="$(ls "${HB_STATE}/incidents/"*soak-abc123.md)"
  local body; body="$(cat "${f}")"
  assert_contains "${body}" "release abc123 failed at soak -- rolled back to old1"
  assert_contains "${body}" "it crashed"
  assert_contains "${body}" "FATAL boom"
  assert_not_contains "${body}" "topsecretvalue"
}

test_incident_unhealthy_rollback_says_down() {
  _load
  hb_report_incident --stage smoke --tag t2 --rollback unhealthy --problem x >/dev/null
  assert_contains "$(cat "${HB_STATE}/incidents/"*smoke-t2.md)" "PRODUCTION DOWN"
}

test_incident_filed_on_github_when_enabled() {
  _load "HB_INCIDENTS=github"
  stub_recording gh 'exit 0'
  HB_GH_BIN=gh hb_report_incident --stage build --tag t3 --problem x >/dev/null
  assert_contains "$(calls gh)" "issue create --repo example/demo"
  assert_eq "" "$(ls "${HB_STATE}/incidents/pending/" 2>/dev/null)" "nothing should stay queued"
}

test_incident_queued_when_github_fails_then_flushed() {
  _load "HB_INCIDENTS=github"
  stub gh 'exit 1'
  HB_GH_BIN=gh hb_report_incident --stage build --tag t4 --problem x >/dev/null
  ls "${HB_STATE}/incidents/pending/"*t4.md >/dev/null || _hb_t_fail "report should be queued"
  stub_recording gh 'exit 0'
  HB_GH_BIN=gh hb_flush_incidents >/dev/null
  assert_contains "$(calls gh)" "--title [demo] release t4 failed at build"
  ls "${HB_STATE}/incidents/pending/"*.md >/dev/null 2>&1 && _hb_t_fail "queue should be empty"
  return 0
}

test_incident_retries_without_missing_labels() {
  _load "HB_INCIDENTS=github"
  stub_recording gh 'case "$*" in *--label*) exit 1 ;; *) exit 0 ;; esac'
  HB_GH_BIN=gh hb_report_incident --stage build --tag t5 --problem x >/dev/null
  assert_eq "2" "$(calls gh | wc -l | tr -d ' ')"
}

test_ci_state_parsing() {
  _load "HB_CI_GATE=required" "HB_CI_CHECK_NAME=gate"
  stub gh 'printf "completed\tsuccess\thttps://ci/1\n"'
  HB_GH_BIN=gh hb_ci_check_state deadbeef
  assert_eq "success" "${CI_STATE}"; assert_eq "https://ci/1" "${CI_URL}"
  stub gh 'printf "completed\tfailure\thttps://ci/2\n"'
  HB_GH_BIN=gh hb_ci_check_state deadbeef
  assert_eq "failure" "${CI_STATE}"
  stub gh 'printf "in_progress\t\thttps://ci/3\n"'
  HB_GH_BIN=gh hb_ci_check_state deadbeef
  assert_eq "pending" "${CI_STATE}"
  stub gh 'printf ""'
  HB_GH_BIN=gh hb_ci_check_state deadbeef
  assert_eq "pending" "${CI_STATE}" "no run yet is pending"
  stub gh 'exit 1'
  HB_GH_RETRY_SECONDS=0 HB_GH_BIN=gh hb_ci_check_state deadbeef
  assert_eq "unknown" "${CI_STATE}" "an unreachable GitHub is unknown, never success"
}

test_watch_pause_and_resume() {
  write_config
  run "${HB}" watch pause
  assert_rc 0
  assert_file "${HOME}/.heisenberg/demo/state/autodeploy-paused"
  run "${HB}" watch
  assert_contains "${OUT}" "paused; skipping"
  run "${HB}" watch resume
  assert_no_file "${HOME}/.heisenberg/demo/state/autodeploy-paused"
}

test_watch_without_checkout_does_nothing() {
  write_config
  run "${HB}" watch
  assert_rc 0
  assert_contains "${OUT}" "no production checkout yet"
}

test_rollback_with_nothing_deployed() {
  write_config
  stub docker 'exit 0'
  run "${HB}" rollback
  assert_rc 1
  assert_contains "${OUT}" "nothing is deployed yet"
}

test_deploy_refuses_a_bad_secrets_file_before_anything_else() {
  write_config
  stub docker 'exit 0'
  mkdir -p "${HOME}/.heisenberg/demo"; echo "X=1" >"${HOME}/.heisenberg/demo/app.env"; chmod 644 "${HOME}/.heisenberg/demo/app.env"
  run "${HB}" deploy
  assert_rc 1
  assert_contains "${OUT}" "fails its policy"
  assert_no_file "${HOME}/.heisenberg/demo/state/deploy.lock"
}
