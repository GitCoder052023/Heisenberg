# hb doctor, against a stubbed Mac.

# A healthy Mac: Apple Silicon, Docker with 8 GB and 10 CPUs, plenty of disk,
# nothing on the ports, autorestart on.
_healthy_mac() {
  stub uname 'case "$1" in -s) echo Darwin ;; -m) echo arm64 ;; *) echo Darwin ;; esac'
  stub sw_vers 'echo 15.1'
  stub docker 'case "$1" in
    info) echo "8589934592 10" ;;
    ps) ;;
    *) ;;
  esac'
  stub df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted"; echo "/dev/disk3s5 488245288 200000000 209715200 45% /System/Volumes/Data"'
  stub lsof 'exit 1'
  stub pmset 'case "$*" in "-g batt") echo "Now drawing from '"'"'AC Power'"'"'" ;; *) echo " autorestart          1" ;; esac'
  stub fdesetup 'echo "FileVault is Off."'
  stub cloudflared 'exit 0'
  stub node 'exit 0'
  write_config
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; echo "X=1" >"${HOME}/.heisenberg/demo/app.env" )
  mkdir -p "${HOME}/.cloudflared" && touch "${HOME}/.cloudflared/hb-demo.yml"
}

test_healthy_mac_passes() {
  _healthy_mac
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "0 problems"
}

test_strict_fails_on_warnings() {
  _healthy_mac
  run "${HB}" doctor --strict
  assert_rc 1   # ci.required false is a warning
  assert_contains "${OUT}" "ci.required is false"
}

test_docker_not_running() {
  _healthy_mac
  stub docker 'exit 1'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "the Docker daemon is not running"
  assert_contains "${OUT}" "open -a Docker"
}

test_docker_vm_too_small_for_two_colours() {
  _healthy_mac
  stub docker 'case "$1" in info) echo "2147483648 10" ;; esac'   # 2 GB
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "a deploy needs about 2816 MB"
}

test_redis_counts_toward_vm_memory() {
  _healthy_mac
  write_config "HB_REDIS=on"
  echo "REDIS_PASSWORD=$(printf 'a%.0s' {1..32})" >>"${HOME}/.heisenberg/demo/app.env"
  stub docker 'case "$1" in info) echo "3221225472 10" ;; esac'   # 3 GB
  run "${HB}" doctor
  assert_contains "${OUT}" "about 3200 MB"
}

test_low_disk_fails() {
  _healthy_mac
  stub df 'echo "h"; echo "/dev/x 1 1 5242880 98% /"'   # 5 GB
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "5 GB free"
}

test_full_but_roomy_disk_warns() {
  _healthy_mac
  stub df 'echo "h"; echo "/dev/x 1 1 41943040 93% /"'   # 40 GB, 93%
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "93% full"
}

test_world_readable_secrets_fail() {
  _healthy_mac
  chmod 644 "${HOME}/.heisenberg/demo/app.env"
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "chmod 600"
}

test_missing_secrets_file_fails() {
  _healthy_mac
  rm "${HOME}/.heisenberg/demo/app.env"
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "hb init creates it"
}

test_redis_without_password_fails() {
  _healthy_mac
  write_config "HB_REDIS=on"
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "REDIS_PASSWORD"
}

test_busy_port_fails_and_names_the_process() {
  _healthy_mac
  stub lsof 'echo "COMMAND PID"; echo "python3 123"'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "port 8090 is already in use by python3"
}

test_port_held_by_own_gateway_is_fine() {
  _healthy_mac
  stub lsof 'echo "COMMAND PID"; echo "com.docker.backend 1"'
  stub docker 'case "$1" in info) echo "8589934592 10" ;; ps) echo "hb-demo-nginx-1" ;; esac'
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "held by this app's gateway"
}

test_autorestart_off_warns_with_fix() {
  _healthy_mac
  stub pmset 'echo " autorestart          0"'
  run "${HB}" doctor
  assert_contains "${OUT}" "sudo pmset -a autorestart 1"
}

test_not_macos_fails() {
  _healthy_mac
  stub uname 'case "$1" in -s) echo Linux ;; *) echo x86_64 ;; esac'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "macOS only"
}

test_missing_tunnel_warns() {
  _healthy_mac
  rm "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "hb tunnel setup"
}

test_ci_gate_requires_signed_in_gh() {
  _healthy_mac
  write_config "HB_CI_GATE=required" "HB_CI_CHECK_NAME=ci"
  stub gh 'exit 1'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "gh auth login"
}

test_doctor_changes_nothing() {
  _healthy_mac
  local before after
  before="$(find "${HOME}" -type f | sort | xargs ls -l | md5)"
  run "${HB}" doctor
  after="$(find "${HOME}" -type f | sort | xargs ls -l | md5)"
  assert_eq "${before}" "${after}" "doctor must be read-only"
}
