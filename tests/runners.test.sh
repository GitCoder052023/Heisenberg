# The optional CI runners module, entirely offline: docker, gh, curl, df, sleep
# and the runner's own scripts are stubs. Nothing is registered with GitHub and
# no container is started, stopped or removed.
#
# Four groups: the autoscale decision (and hb watch calling it), the job-started
# guards, the job-completed reaper, and config validation.

HOOKS="${HB_HOME}/ci-runner/hooks"

# The gh stub applies each call's --jq expression to a JSON fixture, so the
# filters the module sends GitHub are exercised, not just echoed. That needs jq
# on the machine running the tests (gh has it built in, so production does not).
_need_jq() { command -v jq >/dev/null 2>&1 || { echo "skipped: jq is not installed"; return 1; }; }

# --- Fakes ------------------------------------------------------------------------
# docker: containers live as lines in $WORK/dk/running and $WORK/dk/all; the
# runner image's sources stamp in $WORK/dk/stamp (absent = no image).
_fake_docker() {
  mkdir -p "${WORK}/dk"
  stub_recording docker '
D="${WORK}/dk"
case "$1" in
  info) [[ -f "${D}/info-fails" ]] && exit 1; exit 0 ;;
  ps)   if [[ " $* " == *" -a "* ]]; then cat "${D}/all" 2>/dev/null; else cat "${D}/running" 2>/dev/null; fi; exit 0 ;;
  image) [[ -f "${D}/stamp" ]] && { cat "${D}/stamp"; exit 0; }; exit 1 ;;
  build) echo "building"; date +%s >"${D}/stamp"; exit 0 ;;
  network) exit 0 ;;
  run)  [[ -f "${D}/run-fails" ]] && { echo "no such image" >&2; exit 125; }
        name=""; prev=""
        for a in "$@"; do [[ "${prev}" == "--name" ]] && name="${a}"; prev="${a}"; done
        echo "${name}" >>"${D}/running"; echo "${name}" >>"${D}/all"; echo "0123456789ab"; exit 0 ;;
  stop|rm) name="${!#}"
        for f in running all; do
          [[ -f "${D}/${f}" ]] && { grep -vx "${name}" "${D}/${f}" >"${D}/${f}.tmp" || true; mv "${D}/${f}.tmp" "${D}/${f}"; }
        done; exit 0 ;;
esac
exit 0'
}

# gh: `api [-X METHOD] PATH [--jq EXPR]` against fixtures in $WORK/gh.
# $WORK/gh/down makes every call fail, as when GitHub (or the network) is out.
_fake_gh() {
  mkdir -p "${WORK}/gh"
  stub gh '
G="${WORK}/gh"; shift
method=GET; expr=""; path=""
while (($#)); do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --jq) expr="$2"; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
echo "${method} ${path}" >>"${STUBS}/gh.calls"
[[ -f "${G}/down" ]] && exit 1
case "${method} ${path}" in
  "POST "*/registration-token) json="{\"token\":\"tok-SECRET-123\"}" ;;
  "DELETE "*) exit 0 ;;
  "GET "*/actions/runs*) json="$(cat "${G}/runs.json")" ;;
  "GET "*/actions/runners*) json="$(cat "${G}/runners.json" 2>/dev/null || echo "{\"runners\":[]}")" ;;
  *) exit 1 ;;
esac
if [[ -n "${expr}" ]]; then printf "%s" "${json}" | jq -r "${expr}"; else printf "%s" "${json}"; fi'
}

_runs() {   # status... -> the newest runs GitHub lists
  local s json='{"workflow_runs":[' sep=''
  for s in "$@"; do json+="${sep}{\"status\":\"${s}\"}"; sep=','; done
  echo "${json}]}" >"${WORK}/gh/runs.json"
}

_runners_json() { echo "{\"runners\":[$1]}" >"${WORK}/gh/runners.json"; }

_up() { printf '%s\n' "$@" >"${WORK}/dk/running"; printf '%s\n' "$@" >"${WORK}/dk/all"; }

STATE_DIR=""
_rn() {   # extra config lines
  write_config "HB_RUNNERS=on" "$@"
  export HB_GH_ATTEMPTS=1 HB_GH_RETRY_SECONDS=0
  _fake_docker
  _fake_gh
  stub pgrep 'exit 1'
  echo 9999999999 >"${WORK}/dk/stamp"   # a fresh image: newer than any source
  STATE_DIR="${HOME}/.heisenberg/demo/state"
  mkdir -p "${STATE_DIR}"
}

_runs_called() { calls docker | grep -c '^run ' || true; }
_stops_called() { calls docker | grep -c '^stop ' || true; }

# --- Autoscale ----------------------------------------------------------------------

test_autoscale_starts_every_runner_when_a_run_is_queued() {
  _need_jq || return 0
  _rn
  _runs queued completed completed
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "1 run(s) queued or in progress and 0/2 runners up; starting them"
  assert_eq "2" "$(_runs_called)"
  assert_contains "$(calls docker)" "--name hb-demo-runner-1"
  assert_contains "$(calls docker)" "--name hb-demo-runner-2"
  assert_eq "1" "$(calls gh | grep -c registration-token)" "one token serves every runner started together"
}

test_autoscale_counts_runs_in_progress_too() {
  _need_jq || return 0
  _rn
  _runs in_progress completed
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "2" "$(_runs_called)"
}

test_autoscale_starts_nothing_when_every_run_is_completed() {
  _need_jq || return 0
  _rn
  _runs completed completed
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "0" "$(_runs_called)"
  assert_eq "" "${OUT}" "nothing up and nothing to do is silent"
}

test_autoscale_tops_up_to_the_configured_count() {
  _need_jq || return 0
  _rn "HB_RUNNERS_COUNT=3"
  _up hb-demo-runner-2
  _runs queued
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "2" "$(_runs_called)"
  assert_not_contains "$(calls docker)" "--name hb-demo-runner-2 "
}

test_autoscale_marks_idle_rather_than_stopping_the_moment_runs_end() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1 hb-demo-runner-2
  _runs completed
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "idle; stopping them in 10m"
  assert_file "${STATE_DIR}/runners-idle-since"
  assert_eq "0" "$(_stops_called)"
}

test_autoscale_stops_runners_idle_past_the_timeout() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1 hb-demo-runner-2
  _runs completed
  _runners_json '{"id":11,"name":"demo-mac-1","status":"online","busy":false}'
  echo $(($(date +%s) - 11 * 60)) >"${STATE_DIR}/runners-idle-since"
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "idle for 11m; stopping them"
  assert_eq "2" "$(_stops_called)"
  assert_contains "$(calls docker)" "stop -t 30 hb-demo-runner-1"
  assert_no_file "${STATE_DIR}/runners-idle-since"
}

test_autoscale_waits_out_the_idle_window() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1
  _runs completed
  echo $(($(date +%s) - 4 * 60)) >"${STATE_DIR}/runners-idle-since"
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "0" "$(_stops_called)"
}

test_autoscale_never_stops_a_runner_github_says_is_mid_job() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1 hb-demo-runner-2
  _runs completed
  _runners_json '{"id":11,"name":"demo-mac-1","status":"online","busy":true},{"id":12,"name":"other-mac-1","status":"online","busy":false}'
  echo $(($(date +%s) - 30 * 60)) >"${STATE_DIR}/runners-idle-since"
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "one is mid-job; leaving them up"
  assert_eq "0" "$(_stops_called)"
}

test_autoscale_busy_means_ours_not_someone_elses() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1
  _runs completed
  _runners_json '{"id":12,"name":"other-mac-1","status":"online","busy":true}'
  echo $(($(date +%s) - 30 * 60)) >"${STATE_DIR}/runners-idle-since"
  run "${HB}" runners autoscale
  assert_eq "1" "$(_stops_called)" "another machine's busy runner does not keep ours up"
}

test_autoscale_a_run_arriving_clears_the_idle_mark() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1 hb-demo-runner-2
  echo $(($(date +%s) - 30 * 60)) >"${STATE_DIR}/runners-idle-since"
  _runs queued
  run "${HB}" runners autoscale
  assert_rc 0
  assert_no_file "${STATE_DIR}/runners-idle-since"
  assert_eq "0" "$(_runs_called)" "both runners are already up"
  assert_eq "0" "$(_stops_called)"
}

test_autoscale_changes_nothing_when_github_does_not_answer() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1
  echo $(($(date +%s) - 60 * 60)) >"${STATE_DIR}/runners-idle-since"
  touch "${WORK}/gh/down"
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "GitHub did not answer; leaving 1 runner(s) as they are"
  assert_eq "0" "$(_runs_called)"
  assert_eq "0" "$(_stops_called)"
  assert_file "${STATE_DIR}/runners-idle-since"
}

test_autoscale_with_the_module_off_puts_runners_away() {
  _need_jq || return 0
  _rn "HB_RUNNERS=off"
  _up hb-demo-runner-1
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "HB_RUNNERS is off; stopping"
  assert_eq "1" "$(_stops_called)"
  assert_not_contains "$(calls gh)" "actions/runs" "off means GitHub is not polled"
}

test_autoscale_reports_runners_that_will_not_start() {
  _need_jq || return 0
  _rn
  _runs queued
  touch "${WORK}/dk/run-fails"
  run "${HB}" runners autoscale
  assert_rc 1
  assert_contains "${OUT}" "the Linux runners would not start: "
  assert_contains "${OUT}" "could not start hb-demo-runner-1"
}

test_up_rebuilds_an_image_older_than_its_sources() {
  _need_jq || return 0
  _rn
  echo 1 >"${WORK}/dk/stamp"   # built in 1970: every source is newer
  _runs queued
  run "${HB}" runners up
  assert_rc 0
  assert_contains "$(calls docker)" "build --pull --label io.heisenberg.runner-sources="
  # Both architectures' checksums; the image takes the one it downloads.
  assert_contains "$(calls docker)" "--build-arg RUNNER_SHA256_ARM64=670adb2f"
  assert_contains "$(calls docker)" "--build-arg RUNNER_SHA256_X64=baebf204"
  # The build precedes the first runner.
  assert_eq "build" "$(calls docker | grep -E '^(build|run) ' | head -1 | cut -d' ' -f1)"
}

test_up_builds_an_image_without_the_sources_stamp() {
  _need_jq || return 0
  _rn
  rm -f "${WORK}/dk/stamp"
  run "${HB}" runners up
  assert_rc 0
  assert_contains "$(calls docker)" "build --pull"
}

test_up_does_not_rebuild_a_fresh_image() {
  _need_jq || return 0
  _rn
  run "${HB}" runners up
  assert_rc 0
  assert_not_contains "$(calls docker)" "build "
}

test_up_refuses_while_the_module_is_off() {
  _rn "HB_RUNNERS=off"
  run "${HB}" runners up
  assert_rc 1
  assert_contains "${OUT}" "Set runners.enabled to true"
  assert_eq "0" "$(_runs_called)"
}

test_up_fails_cleanly_without_a_registration_token() {
  _need_jq || return 0
  _rn
  touch "${WORK}/gh/down"
  run "${HB}" runners up
  assert_rc 1
  assert_contains "${OUT}" "could not mint a runner registration token"
  assert_eq "0" "$(_runs_called)"
}

test_runner_containers_are_capped_and_carry_no_reaping_markers() {
  _need_jq || return 0
  _rn "HB_RUNNERS_MEMORY=3g" "HB_RUNNERS_CPUS=2.5"
  run "${HB}" runners up
  assert_rc 0
  local r; r="$(calls docker | grep '^run ' | head -1)"
  assert_contains "${r}" "--memory 3g --memory-swap 3g"
  assert_contains "${r}" "--cpus 2.5"
  assert_contains "${r}" "--restart no"
  assert_contains "${r}" "${STATE_DIR}:/host-state:ro"
  assert_contains "${r}" "-e HB_GUARD_REQUIRE_MOUNT=1" "a container must refuse jobs without the state mount"
  assert_contains "${r}" "--add-host host.docker.internal:host-gateway"
  assert_contains "${r}" "-v /var/run/docker.sock:/var/run/docker.sock"
  assert_contains "${r}" "-e HB_JOB_LABEL=io.heisenberg.ci-job=true"
  assert_contains "${r}" "-e HB_JOB_OWNER_LABEL=io.heisenberg.ci-runner=demo-mac-1"
  assert_contains "${r}" "-e HB_GUARD_PROD_URL=http://host.docker.internal:8091/ready"
  # The runner itself must never look like something a job's cleanup removes.
  assert_not_contains "${r}" "--label io.heisenberg.ci-job"
  assert_not_contains "${r}" "--label io.heisenberg.ci-runner"
  assert_contains "${r}" "--label io.heisenberg.role=ci-runner"
}

test_registration_token_is_never_written_to_disk() {
  _need_jq || return 0
  _rn
  run "${HB}" runners up
  assert_rc 0
  assert_contains "$(calls docker)" "-e RUNNER_TOKEN=tok-SECRET-123" "handed to the container in its environment"
  local found; found="$(grep -rl 'tok-SECRET-123' "${HOME}" "${WORK}" 2>/dev/null || true)"
  assert_eq "" "${found}" "the token reached a file"
}

test_entrypoint_drops_the_token_before_the_runner_starts() {
  # Static, because the entrypoint only runs inside the runner image.
  local e; e="$(cat "${HB_HOME}/ci-runner/entrypoint.sh")"
  assert_contains "${e}" "unset RUNNER_TOKEN"
  assert_not_contains "$(grep -- '--preserve-env' "${HB_HOME}/ci-runner/entrypoint.sh")" "TOKEN"
}

test_down_stops_runners_and_forgets_only_our_offline_registrations() {
  _need_jq || return 0
  _rn
  _up hb-demo-runner-1 hb-demo-runner-2
  _runners_json '{"id":11,"name":"demo-mac-1","status":"offline","busy":false},{"id":12,"name":"demo-mac-2","status":"online","busy":false},{"id":13,"name":"demo-mac-native","status":"offline","busy":false},{"id":14,"name":"other-mac-1","status":"offline","busy":false}'
  run "${HB}" runners down
  assert_rc 0
  assert_eq "2" "$(_stops_called)"
  assert_eq "DELETE repos/example/demo/actions/runners/11" "$(calls gh | grep '^DELETE')" \
    "only our own offline Linux runner; never the native one or another machine's"
}

test_watch_scales_runners_even_while_auto_deploy_is_paused() {
  _need_jq || return 0
  _rn
  touch "${STATE_DIR}/autodeploy-paused"
  _runs queued
  run "${HB}" watch
  assert_rc 0
  assert_contains "${OUT}" "runners: 1 run(s) queued or in progress"
  assert_contains "${OUT}" "paused; skipping"
  assert_eq "2" "$(_runs_called)"
}

test_watch_carries_on_when_runners_fail() {
  _need_jq || return 0
  _rn
  touch "${STATE_DIR}/autodeploy-paused"
  _runs queued
  touch "${WORK}/dk/run-fails"
  run "${HB}" watch
  assert_rc 0
  assert_contains "${OUT}" "would not start"
  assert_contains "${OUT}" "paused; skipping"
}

test_watch_leaves_github_alone_when_runners_are_off() {
  _need_jq || return 0
  _rn "HB_RUNNERS=off"
  touch "${STATE_DIR}/autodeploy-paused"
  run "${HB}" watch
  assert_rc 0
  assert_not_contains "$(calls gh)" "actions/runs"
  assert_not_contains "${OUT}" "runners:"
}

# --- The native macOS runner ---------------------------------------------------------

_macos_dir() {   # a runner that is already installed, with a recording svc.sh
  local d="${HOME}/.heisenberg/demo/runner-macos"
  mkdir -p "${d}"
  echo '{}' >"${d}/.runner"
  printf '#!/bin/bash\necho "$*" >>"%s/svc.calls"\n' "${d}" >"${d}/svc.sh"
  chmod +x "${d}/svc.sh"
  echo "${d}"
}

test_macos_runner_starts_with_the_others_and_rewrites_its_env() {
  _need_jq || return 0
  export HB_OS=darwin
  _rn "HB_RUNNERS_MACOS=on"
  local d; d="$(_macos_dir)"
  echo "HB_GUARD_REAP=1" >"${d}/.env"   # an older install's setting
  _up hb-demo-runner-1 hb-demo-runner-2
  _runs queued
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "start" "$(cat "${d}/svc.calls")"
  local env; env="$(cat "${d}/.env")"
  assert_contains "${env}" "HB_GUARD_REAP=0"
  assert_not_contains "${env}" "HB_GUARD_REAP=1"
  assert_contains "${env}" "ACTIONS_RUNNER_HOOK_JOB_STARTED=${HB_HOME}/ci-runner/hooks/job-started.sh"
  assert_contains "${env}" "HB_GUARD_STATE=${STATE_DIR}"
  assert_contains "${env}" "HB_GUARD_PROD_URL=http://127.0.0.1:8091/ready"
  assert_contains "${env}" "HB_GUARD_REQUIRE_MOUNT=0" "the native runner reads the host's own directory"
}

test_macos_runner_left_running_after_a_reboot_is_stopped_when_idle() {
  _need_jq || return 0
  export HB_OS=darwin
  _rn "HB_RUNNERS_MACOS=on"
  local d; d="$(_macos_dir)"
  stub pgrep 'exit 0'   # launchd started it at login; no Linux runner is up
  _runs completed
  echo $(($(date +%s) - 11 * 60)) >"${STATE_DIR}/runners-idle-since"
  run "${HB}" runners autoscale
  assert_rc 0
  assert_contains "${OUT}" "stopping them"
  assert_eq "stop" "$(cat "${d}/svc.calls")"
}

_fake_runner_tarball() {   # -> path of a tarball shaped like GitHub's release
  local src="${WORK}/release"
  mkdir -p "${src}"
  printf '#!/bin/bash\necho "$*" >>"$(pwd)/config.calls"\n[[ "$1" == remove ]] || echo "{}" >.runner\n' >"${src}/config.sh"
  printf '#!/bin/bash\necho "$*" >>"$(pwd)/svc.calls"\n' >"${src}/svc.sh"
  chmod +x "${src}/config.sh" "${src}/svc.sh"
  tar czf "${WORK}/runner.tar.gz" -C "${src}" config.sh svc.sh
  echo "${WORK}/runner.tar.gz"
}

test_macos_install_verifies_the_checksum_then_registers_stopped() {
  _need_jq || return 0
  export HB_OS=darwin
  local tgz sha; tgz="$(_fake_runner_tarball)"; sha="$(sha256_of "${tgz}")"
  _rn "HB_RUNNERS_MACOS=on" "HB_RUNNERS_SHA256_MACOS=${sha}"
  stub curl "prev=''; for a in \"\$@\"; do [[ \"\${prev}\" == -o ]] && cp '${tgz}' \"\${a}\"; prev=\"\${a}\"; done"
  run "${HB}" runners macos install
  assert_rc 0
  local d="${HOME}/.heisenberg/demo/runner-macos"
  assert_contains "${OUT}" "checksum verified"
  assert_contains "$(cat "${d}/config.calls")" "--name demo-mac-native --labels self-hosted,macOS,ARM64,hb-demo-native"
  assert_contains "$(cat "${d}/config.calls")" "--url https://github.com/example/demo"
  assert_eq "install stop" "$(tr '\n' ' ' <"${d}/svc.calls" | sed 's/ $//')" "installed, then stopped until a run needs it"
  assert_file "${d}/.env"
  assert_no_file "${d}/runner.tar.gz"
}

test_macos_install_refuses_a_tarball_with_the_wrong_checksum() {
  _need_jq || return 0
  export HB_OS=darwin
  local tgz; tgz="$(_fake_runner_tarball)"
  _rn "HB_RUNNERS_MACOS=on" "HB_RUNNERS_SHA256_MACOS=$(printf '0%.0s' $(seq 64))"
  stub curl "prev=''; for a in \"\$@\"; do [[ \"\${prev}\" == -o ]] && cp '${tgz}' \"\${a}\"; prev=\"\${a}\"; done"
  run "${HB}" runners macos install
  assert_rc 1
  assert_contains "${OUT}" "checksum mismatch"
  assert_no_file "${HOME}/.heisenberg/demo/runner-macos/config.sh" "nothing unpacked"
  assert_not_contains "$(calls gh)" "registration-token"
}

# --- job-started: the guards ------------------------------------------------------------

_guard() {   # a healthy host; tests break one thing
  export HB_GUARD_STATE="${WORK}/host-state"
  mkdir -p "${HB_GUARD_STATE}"
  # A runner container with the state directory bind-mounted, as hb runners up
  # starts it: the mount table (a fixture, on any platform) lists it.
  export HB_GUARD_REQUIRE_MOUNT=1 HB_GUARD_MOUNTINFO="${WORK}/mountinfo"
  _mounts / "${HB_GUARD_STATE}"
  export HB_GUARD_MIN_FREE_GB=25 HB_GUARD_PROD_URL="http://127.0.0.1:1/ready" \
         HB_GUARD_HEALTH_ATTEMPTS=3 HB_GUARD_HEALTH_RETRY_SECONDS=10 HB_GUARD_LOCK_WAIT_SECONDS=0 \
         HB_GUARD_REQUIRE_PROD=1 HB_GUARD_REQUIRE_DOCKER=1
  echo $((100 * 1024 * 1024)) >"${WORK}/free-kb"   # 100 GiB
  stub df "echo 'Filesystem 1024-blocks Used Available Capacity Mounted'; echo \"/dev/disk 999999999 1 \$(cat '${WORK}/free-kb') 1% /\""
  # One exit status per readiness probe, in order; the last one repeats.
  echo 0 >"${WORK}/health"
  stub_recording curl "n=\$(grep -c . '${STUBS}/curl.calls'); v=\"\$(sed -n \"\${n}p\" '${WORK}/health')\"; [[ -n \"\${v}\" ]] || v=\"\$(tail -1 '${WORK}/health')\"; exit \"\${v}\""
  # sleep is the hook's only clock: instant here, and it can play a deploy
  # that finishes (releases its lock) a set number of seconds into the wait.
  echo 0 >"${WORK}/slept"
  stub sleep "t=\$((\$(cat '${WORK}/slept') + \$1)); echo \"\${t}\" >'${WORK}/slept'
[[ -f '${WORK}/release-at' && \${t} -ge \$(cat '${WORK}/release-at') ]] && rm -rf '${HB_GUARD_STATE}/deploy.lock'
exit 0"
  stub_recording docker "[[ \"\$1\" == info && -f '${WORK}/docker-down' ]] && exit 1; exit 0"
}

_mounts() {   # mount points... -> the mount table the guard reads, in mountinfo's format
  local m i=20
  : >"${HB_GUARD_MOUNTINFO}"
  for m in "$@"; do
    i=$((i + 1))
    printf '%s 1 0:%s / %s ro,relatime - ext4 /dev/vda1 ro\n' "${i}" "${i}" "${m// /\\040}" >>"${HB_GUARD_MOUNTINFO}"
  done
}

# -e is how the runner invokes hooks; without it a hook that dies on an empty
# grep would pass here and fail every real job.
_started() { run bash -e "${HOOKS}/job-started.sh"; }

_refused() {   # pattern
  assert_rc 1
  assert_match "${OUT}" "::error::host guard: "
  assert_contains "${OUT}" "$1"
}

test_guard_lets_a_job_run_on_a_healthy_host() {
  _guard
  _started
  assert_rc 0
  assert_contains "${OUT}" "host free space: 100 GiB (floor 25 GiB)"
  assert_contains "${OUT}" "production: ready"
  assert_contains "${OUT}" "docker: answering"
  assert_contains "${OUT}" "host guard passed"
  assert_not_contains "${OUT}" "::error::"
}

test_guard_refuses_low_disk() {
  _guard
  echo $((12 * 1024 * 1024)) >"${WORK}/free-kb"
  _started
  _refused "only 12 GiB free on the host; need 25"
}

test_guard_refuses_when_the_state_directory_is_missing() {
  _guard
  rm -rf "${HB_GUARD_STATE}"
  _started
  _refused "does not exist, so the host's free space cannot be checked"
}

test_guard_refuses_a_state_directory_that_is_not_a_mount() {
  # Without the bind mount, df would measure the container's own overlay:
  # plenty of room while the host is full.
  _guard
  _mounts / /etc/hostname
  _started
  _refused "exists but is not a mount, so it would measure this container's disk, not the host's"
  assert_eq "" "$(calls docker)" "refused before anything else ran"
}

test_guard_finds_a_mount_point_with_a_space() {
  _guard
  export HB_GUARD_STATE="${WORK}/host state"
  mkdir -p "${HB_GUARD_STATE}"
  _mounts / "${WORK}/host" "${HB_GUARD_STATE}"
  _started
  assert_rc 0
  assert_contains "${OUT}" "host guard passed"
  _mounts / "${WORK}/host"
  _started
  _refused "is not a mount"
}

test_guard_falls_back_to_mountpoint_without_a_mount_table() {
  _guard
  export HB_GUARD_MOUNTINFO="${WORK}/no-such-table"
  stub mountpoint 'exit 0'
  _started
  assert_rc 0
  stub mountpoint 'exit 1'
  _started
  _refused "is not a mount"
}

test_guard_on_a_native_runner_needs_no_mount() {
  _guard
  export HB_GUARD_REQUIRE_MOUNT=0
  _mounts /
  _started
  assert_rc 0
  assert_contains "${OUT}" "host guard passed"
}

test_guard_waits_for_a_deploy_holding_the_lock_then_runs() {
  _guard
  export HB_GUARD_LOCK_WAIT_SECONDS=900
  mkdir "${HB_GUARD_STATE}/deploy.lock"; echo 4242 >"${HB_GUARD_STATE}/deploy.lock/pid"
  echo 20 >"${WORK}/release-at"
  _started
  assert_rc 0
  assert_contains "${OUT}" "a production deploy holds"
  assert_contains "${OUT}" "the deploy finished after ~20s; carrying on"
  assert_contains "${OUT}" "host guard passed"
}

test_guard_refuses_a_lock_held_past_the_wait() {
  _guard
  export HB_GUARD_LOCK_WAIT_SECONDS=60
  mkdir "${HB_GUARD_STATE}/deploy.lock"; echo 4242 >"${HB_GUARD_STATE}/deploy.lock/pid"
  _started
  _refused "has held ${HB_GUARD_STATE}/deploy.lock for over 60s (pid 4242)"
  assert_eq "60" "$(cat "${WORK}/slept")" "it waited the whole window, no more"
}

test_guard_rides_out_a_health_probe_that_blips() {
  _guard
  printf '7\n0\n' >"${WORK}/health"
  _started
  assert_rc 0
  assert_contains "${OUT}" "probe 1/3"
  assert_contains "${OUT}" "production: ready"
}

test_guard_refuses_when_production_stays_unhealthy() {
  _guard
  echo 7 >"${WORK}/health"
  _started
  _refused "production is not reporting ready at http://127.0.0.1:1/ready (3 probes)"
  assert_eq "3" "$(calls curl | grep -c .)"
}

test_guard_skips_production_health_when_not_required() {
  _guard
  export HB_GUARD_REQUIRE_PROD=0
  echo 7 >"${WORK}/health"
  _started
  assert_rc 0
  assert_contains "${OUT}" "production health: not required"
  assert_eq "" "$(calls curl)"
}

test_guard_refuses_a_silent_docker_daemon() {
  _guard
  touch "${WORK}/docker-down"
  _started
  _refused "the Docker daemon is not answering"
}

test_guard_refuses_a_nonsense_setting_rather_than_guessing() {
  _guard
  export HB_GUARD_MIN_FREE_GB=lots
  _started
  _refused "HB_GUARD_MIN_FREE_GB is 'lots'"
}

# --- job-completed: the reaper ---------------------------------------------------------
# The docker stub ignores --filter entirely, as if the daemon's own filtering
# were wrong: every container and network comes back, so what is under test is
# the hook's own checks, which are what production's safety rests on.

_reaper() {
  mkdir -p "${WORK}/dk/c" "${WORK}/dk/i" "${WORK}/dk/n" "${WORK}/host-state"
  export HB_GUARD_STATE="${WORK}/host-state" HB_GUARD_REAP=1 HB_GUARD_SELF_ID=self00000000 \
         HB_JOB_LABEL="io.heisenberg.ci-job=true" HB_JOB_OWNER_LABEL="io.heisenberg.ci-runner=demo-mac-1"
  stub df "echo h; echo 'x 1 1 52428800 1% /'"
  stub_recording docker '
D="${WORK}/dk"
lbl() { [[ -f "$1" ]] && awk -v k="$2" "index(\$0, k \"=\") == 1 { print substr(\$0, length(k) + 2) }" "$1"; return 0; }
key() { sed -n "s/.*Labels \"\([^\"]*\)\".*/\1/p" <<<"$1"; }
case "$1 $2" in
  "ps -aq") ls "${D}/c" ;;
  "inspect -f")
    case "$3" in
      *Labels*) lbl "${D}/c/$4/labels" "$(key "$3")" ;;
      *.Name*)  echo "/$(cat "${D}/c/$4/name" 2>/dev/null || echo "$4")" ;;
      *.Image*) cat "${D}/c/$4/image" 2>/dev/null ;;
    esac ;;
  "image inspect") lbl "${D}/i/$5/labels" "$(key "$4")" ;;
  "network ls") ls "${D}/n" ;;
  "network inspect") lbl "${D}/n/$5/labels" "$(key "$4")" ;;
  "images --format") cat "${D}/tags" 2>/dev/null ;;
esac
exit 0'
}

_container() {   # id [label...]
  local id="$1"; shift
  mkdir -p "${WORK}/dk/c/${id}"
  echo "${id}-name" >"${WORK}/dk/c/${id}/name"
  echo "img-${id}" >"${WORK}/dk/c/${id}/image"
  printf '%s\n' "$@" >"${WORK}/dk/c/${id}/labels"
}

_network() { local id="$1"; shift; mkdir -p "${WORK}/dk/n/${id}"; printf '%s\n' "$@" >"${WORK}/dk/n/${id}/labels"; }

_completed() { run bash -e "${HOOKS}/job-completed.sh"; }

_removed() { calls docker | sed -n 's/^rm -f -v //p' | sort | tr '\n' ' ' | sed 's/ $//'; }

JOB="io.heisenberg.ci-job=true"
MINE="io.heisenberg.ci-runner=demo-mac-1"

test_reaper_removes_only_containers_carrying_both_markers() {
  _reaper
  _container both "${JOB}" "${MINE}"
  _container job-only "${JOB}"
  _container owner-only "${MINE}"
  _container other-runner "${JOB}" "io.heisenberg.ci-runner=demo-mac-2"
  _container production "io.heisenberg.app=demo" "io.heisenberg.role=app"
  _container wrong-value "io.heisenberg.ci-job=false" "${MINE}"
  _completed
  assert_rc 0
  assert_eq "both" "$(_removed)"
}

test_reaper_never_removes_a_compose_project_container() {
  _reaper
  _container prod-api "${JOB}" "${MINE}" "com.docker.compose.project=hb-demo"
  _completed
  assert_rc 0
  assert_eq "" "$(_removed)"
  assert_contains "${OUT}" "leaving prod-api-name alone: it belongs to compose project hb-demo"
}

test_reaper_ignores_markers_inherited_from_an_image() {
  # The incident: the owner label sat on a CI-built image, the production
  # container started from it inherited it, and the reaper removed it.
  _reaper
  _container from-labelled-image "${JOB}" "${MINE}"
  mkdir -p "${WORK}/dk/i/img-from-labelled-image"
  printf '%s\n' "${MINE}" >"${WORK}/dk/i/img-from-labelled-image/labels"
  _container clean "${JOB}" "${MINE}"
  _completed
  assert_rc 0
  assert_eq "clean" "$(_removed)"
  assert_contains "${OUT}" "its markers come from its image"
}

test_reaper_never_removes_its_own_runner() {
  _reaper
  _container self00000000 "${JOB}" "${MINE}"
  _completed
  assert_eq "" "$(_removed)"
}

test_reaper_without_markers_removes_nothing() {
  _reaper
  unset HB_JOB_OWNER_LABEL
  _container both "${JOB}" "${MINE}"
  _completed
  assert_rc 0
  assert_eq "" "$(_removed)"
  assert_contains "${OUT}" "removing nothing"
}

test_reaper_defaults_by_platform() {
  _reaper
  unset HB_GUARD_REAP
  _container both "${JOB}" "${MINE}"
  stub uname 'echo Darwin'
  _completed
  assert_eq "" "$(_removed)" "a native macOS runner removes nothing unless told to"
  stub uname 'echo Linux'
  _completed
  assert_eq "both" "$(_removed)" "the Linux container reaps its own job's leftovers by default"
}

test_reaper_networks_need_both_markers_and_no_compose_project() {
  _reaper
  _network jobnet "${JOB}" "${MINE}"
  _network composenet "${JOB}" "${MINE}" "com.docker.compose.project=hb-demo"
  _network halfnet "${MINE}"
  _completed
  assert_rc 0
  assert_eq "network rm jobnet" "$(calls docker | grep '^network rm')"
  assert_contains "$(calls docker)" "network disconnect -f jobnet self00000000"
}

test_reaper_bounds_app_images_but_never_takes_production_tags() {
  _reaper
  export HB_GUARD_IMAGE_NAME=demo HB_GUARD_IMAGE_KEEP=2
  printf '%s\n' t9 t8 ci-77 t7 t6 t5 t4 '<none>' >"${WORK}/dk/tags"   # newest first
  echo t5 >"${WORK}/host-state/current-tag"
  echo t4 >"${WORK}/host-state/last-good-tag"
  echo t6 >"${WORK}/host-state/tag-green"
  _completed
  assert_rc 0
  assert_eq "demo:t7" "$(calls docker | sed -n 's/^image rm //p' | tr '\n' ' ' | sed 's/ $//')"
}

test_reaper_never_uses_broad_prunes() {
  _reaper
  _completed
  assert_contains "$(calls docker)" "image prune -f"
  assert_contains "$(calls docker)" "builder prune -f --keep-storage 8GB"
  assert_not_contains "$(calls docker)" "system prune"
  assert_not_contains "$(calls docker)" "volume"
  assert_not_contains "$(calls docker)" "image prune -a"
}

# --- Configuration ------------------------------------------------------------------------

test_runner_defaults_are_valid_and_off() {
  write_config
  run "${HB}" config --get HB_RUNNERS
  assert_eq "off" "${OUT}"
  run "${HB}" config --get HB_RUNNERS_NAME
  assert_eq "demo-mac" "${OUT}"
  run "${HB}" config --check
  assert_rc 0
}

test_runners_on_needs_a_github_repository() {
  write_config "HB_RUNNERS=on" "HB_GIT_URL=https://gitlab.com/acme/shop.git"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "runners.enabled needs a GitHub repository"
}

test_runner_settings_are_validated() {
  # As overrides, so the format checks run on values the manifest's types let through.
  write_config
  run env "HB_RUNNERS=yes" "HB_RUNNERS_COUNT=9" "HB_RUNNERS_IDLE_MINUTES=0" "HB_RUNNERS_MEMORY=lots" \
    "HB_RUNNERS_CPUS=four" "HB_RUNNERS_BUILD_CACHE=8" "HB_RUNNERS_LABELS=self-hosted, linux" \
    "HB_RUNNERS_SHA256_LINUX=abc" "HB_RUNNERS_SHA256_LINUX_X64=def" "HB_RUNNERS_VERSION=latest" "HB_RUNNERS_PACKAGES=curl;rm" \
    "HB_RUNNERS_NAME=my mac" "HB_RUNNERS_MIN_FREE_GB=-1" "${HB}" config --check
  assert_rc 1
  local e
  for e in "HB_RUNNERS='yes'" "HB_RUNNERS_COUNT='9'" "HB_RUNNERS_IDLE_MINUTES='0'" "HB_RUNNERS_MEMORY='lots'" \
           "HB_RUNNERS_CPUS='four'" "HB_RUNNERS_BUILD_CACHE='8'" "HB_RUNNERS_LABELS=" "HB_RUNNERS_SHA256_LINUX='abc'" "HB_RUNNERS_SHA256_LINUX_X64='def'" \
           "HB_RUNNERS_VERSION='latest'" "HB_RUNNERS_PACKAGES=" "HB_RUNNERS_NAME=" "HB_RUNNERS_MIN_FREE_GB='-1'"; do
    assert_contains "${OUT}" "${e}"
  done
}

test_macos_runner_needs_the_module_on() {
  export HB_OS=darwin
  write_config "HB_RUNNERS_MACOS=on"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "runners.macos.enabled needs runners.enabled"
}

test_runners_command_is_listed() {
  write_config
  run "${HB}" help
  assert_contains "${OUT}" "runners"
  run "${HB}" help runners
  assert_contains "${OUT}" "hb runners status | up | down | autoscale"
}

# --- Linux -------------------------------------------------------------------------------

test_macos_runner_is_refused_on_linux() {
  export HB_OS=linux
  write_config "HB_RUNNERS=on" "HB_RUNNERS_MACOS=on"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "the native macOS runner needs macOS, and this is Linux"
  export HB_OS=darwin
  run "${HB}" config --check
  assert_rc 0
}

test_runners_macos_commands_are_refused_on_linux() {
  export HB_OS=linux
  _rn
  local sub
  for sub in install uninstall status; do
    run "${HB}" runners macos "${sub}"
    assert_rc 1
    assert_contains "${OUT}" "the native macOS runner needs macOS; this is Linux"
  done
  assert_eq "" "$(calls gh)" "nothing reached GitHub"
}

test_linux_ignores_a_macos_runner_directory() {
  _need_jq || return 0
  export HB_OS=linux
  _rn
  _macos_dir >/dev/null
  stub_recording pgrep 'exit 0'
  _up hb-demo-runner-1
  _runs completed
  echo $(($(date +%s) - 11 * 60)) >"${STATE_DIR}/runners-idle-since"
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "1" "$(_stops_called)"
  assert_no_file "${HOME}/.heisenberg/demo/runner-macos/svc.calls" "the native runner's service was never touched"
  assert_eq "" "$(calls pgrep)"
}

test_linux_runners_start_like_the_macs() {
  _need_jq || return 0
  export HB_OS=linux
  _rn
  _runs queued
  run "${HB}" runners autoscale
  assert_rc 0
  assert_eq "2" "$(_runs_called)"
  local r; r="$(calls docker | grep '^run ' | head -1)"
  assert_contains "${r}" "--add-host host.docker.internal:host-gateway"
  assert_contains "${r}" "-v /var/run/docker.sock:/var/run/docker.sock"
  assert_contains "${r}" "-e HB_GUARD_REQUIRE_MOUNT=1"
}

test_runner_labels_follow_the_architecture() {
  write_config
  stub uname 'case "$1" in -m) echo x86_64 ;; -s) echo Linux ;; *) echo Linux ;; esac'
  run "${HB}" config --get HB_RUNNERS_LABELS
  assert_eq "self-hosted,linux,x64,hb-demo" "${OUT}"
  stub uname 'case "$1" in -m) echo aarch64 ;; -s) echo Linux ;; *) echo Linux ;; esac'
  run "${HB}" config --get HB_RUNNERS_LABELS
  assert_eq "self-hosted,linux,arm64,hb-demo" "${OUT}"
}

test_runner_image_builds_for_either_architecture() {
  # Static: the image builds only where Docker runs, and here nothing does.
  local d; d="$(cat "${HB_HOME}/ci-runner/Dockerfile")"
  assert_contains "${d}" 'arm64) arch=arm64; sha="${RUNNER_SHA256_ARM64}"'
  assert_contains "${d}" 'amd64) arch=x64;   sha="${RUNNER_SHA256_X64}"'
  assert_contains "${d}" 'actions-runner-linux-${arch}-${RUNNER_VERSION}.tar.gz'
  assert_contains "${d}" 'sha256sum -c -'
  assert_not_contains "${d}" "arch=arm64 signed-by" "apt sources pinned to one architecture"
  assert_eq "$(sed -n 's/^HB_RUNNERS_SHA256_LINUX_X64="\${HB_RUNNERS_SHA256_LINUX_X64:-\(.*\)}"$/\1/p' "${HB_HOME}/lib/defaults.env")" \
    "$(sed -n 's/^ARG RUNNER_SHA256_X64=//p' "${HB_HOME}/ci-runner/Dockerfile")" "the Dockerfile's fallback checksum must match the default"
  assert_eq "$(sed -n 's/^HB_RUNNERS_SHA256_LINUX="\${HB_RUNNERS_SHA256_LINUX:-\(.*\)}"$/\1/p' "${HB_HOME}/lib/defaults.env")" \
    "$(sed -n 's/^ARG RUNNER_SHA256_ARM64=//p' "${HB_HOME}/ci-runner/Dockerfile")"
}

test_entrypoint_passes_the_mount_requirement_to_the_hooks() {
  assert_contains "$(grep -- '--preserve-env' "${HB_HOME}/ci-runner/entrypoint.sh")" "HB_GUARD_REQUIRE_MOUNT"
}
