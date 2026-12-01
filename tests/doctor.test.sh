# hb doctor, against a stubbed Mac and a stubbed Linux server. HB_OS picks the
# platform, so both run on either.

# A healthy Mac: Apple Silicon, Docker with 8 GB and 10 CPUs, plenty of disk,
# nothing on the ports, autorestart on.
_healthy_mac() {
  export HB_OS=darwin
  # Only the architecture is played: the platform is HB_OS, and the tests'
  # own helpers ask the real uname which JavaScript engine reads manifests.
  local real_uname; real_uname="$(command -v uname)"
  stub uname "case \"\$1\" in -m) echo arm64 ;; *) exec '${real_uname}' \"\$@\" ;; esac"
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
  stub_node_reporting 24.0.0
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
  before="$(find "${HOME}" -type f | sort | xargs ls -l | checksum)"
  run "${HB}" doctor
  after="$(find "${HOME}" -type f | sort | xargs ls -l | checksum)"
  assert_eq "${before}" "${after}" "doctor must be read-only"
}

test_macos_checks_nothing_linux() {
  _healthy_mac
  stub_recording systemctl
  stub_recording loginctl
  stub_recording timedatectl
  run "${HB}" doctor
  assert_rc 0
  assert_eq "" "$(calls systemctl)$(calls loginctl)$(calls timedatectl)"
  assert_not_contains "${OUT}" "lingering"
}

# --- Linux -------------------------------------------------------------------------
# A healthy Linux server: Ubuntu 24.04 on x86_64, Docker Engine with compose v2,
# 16 GB of memory, a systemd user manager with lingering on, NTP in sync, no
# battery, nothing on the ports.
_healthy_linux() {
  export HB_OS=linux
  local real_uname; real_uname="$(command -v uname)"
  stub uname "case \"\$1\" in -m) echo x86_64 ;; -r) echo 6.8.0-45-generic ;; *) exec '${real_uname}' \"\$@\" ;; esac"
  export HB_DOCTOR_OS_RELEASE="${WORK}/os-release" HB_DOCTOR_MEMINFO="${WORK}/meminfo" \
         HB_DOCTOR_POWER_SUPPLY="${WORK}/power_supply"
  printf '%s\n' 'PRETTY_NAME="Ubuntu 24.04.1 LTS"' 'NAME="Ubuntu"' 'VERSION_ID="24.04"' 'ID=ubuntu' 'ID_LIKE=debian' \
    >"${HB_DOCTOR_OS_RELEASE}"
  printf '%s\n' 'MemTotal:       16330000 kB' 'MemFree:         1000000 kB' 'MemAvailable:   9000000 kB' \
    >"${HB_DOCTOR_MEMINFO}"
  mkdir -p "${HB_DOCTOR_POWER_SUPPLY}/AC"; echo Mains >"${HB_DOCTOR_POWER_SUPPLY}/AC/type"
  # Docker Engine reports the host's memory too; the check reads /proc/meminfo.
  stub docker 'case "$1" in
    info) echo "16721920000 8 Ubuntu 24.04.1 LTS" ;;
    compose) echo "2.29.7" ;;
    ps) ;;
  esac'
  stub systemctl 'case "$*" in
    "--user show-environment") echo "HOME=/home/x" ;;
    "is-enabled "*) echo static ;;
  esac'
  stub loginctl 'echo yes'
  stub timedatectl 'echo yes'
  stub df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"; echo "/dev/sda1 488245288 200000000 209715200 45% /"'
  stub lsof 'exit 1'
  stub ss 'exit 0'
  stub_recording pmset
  stub_recording sw_vers
  stub_recording fdesetup
  stub cloudflared 'exit 0'
  stub_node_reporting 24.0.0
  write_config
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; echo "X=1" >"${HOME}/.heisenberg/demo/app.env" )
  mkdir -p "${HOME}/.cloudflared" && touch "${HOME}/.cloudflared/hb-demo.yml"
}

test_linux_healthy_host_passes() {
  _healthy_linux
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "0 problems"
  assert_contains "${OUT}" "Ubuntu 24.04.1 LTS (kernel 6.8.0-45-generic, x86_64)"
  assert_contains "${OUT}" "systemd user manager answering"
  assert_contains "${OUT}" "lingering on"
  assert_contains "${OUT}" "Docker Engine running, reachable by $(id -un) without sudo"
  assert_contains "${OUT}" "docker compose 2.29.7"
  assert_contains "${OUT}" "memory 15947 MB (a deploy needs about 2816 MB)"
  assert_contains "${OUT}" "8 CPUs (app ceiling 2)"
  assert_contains "${OUT}" "clock synchronised"
  assert_contains "${OUT}" "port 8090 free"
  assert_not_contains "${OUT}" "Mac"
  assert_not_contains "${OUT}" "brew"
}

test_linux_runs_no_macos_tools() {
  _healthy_linux
  run "${HB}" doctor
  assert_rc 0
  assert_eq "" "$(calls pmset)$(calls sw_vers)$(calls fdesetup)"
}

test_linux_docker_without_the_docker_group_fails_with_the_fix() {
  _healthy_linux
  stub docker 'case "$1" in info) echo "permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock" >&2; exit 1 ;; esac'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "cannot reach the Docker daemon without sudo"
  assert_contains "${OUT}" "sudo usermod -aG docker $(id -un)"
  assert_not_contains "${OUT}" "not running"
}

test_linux_docker_not_running() {
  _healthy_linux
  stub docker 'case "$1" in info) echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?" >&2; exit 1 ;; esac'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "the Docker daemon is not running"
  assert_contains "${OUT}" "sudo systemctl enable --now docker"
  assert_not_contains "${OUT}" "open -a Docker"
}

test_linux_needs_compose_v2() {
  _healthy_linux
  stub docker 'case "$1" in info) echo "16721920000 8 Debian GNU/Linux 12 (bookworm)" ;; compose) exit 1 ;; esac'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "docker compose v2 not found"
  assert_contains "${OUT}" "docker-compose-plugin"
}

test_linux_memory_comes_from_meminfo_on_engine() {
  _healthy_linux
  echo 'MemTotal:        2097152 kB' >"${HB_DOCTOR_MEMINFO}"   # 2 GB host; docker info still says 16 GB
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "2048 MB of memory; a deploy needs about 2816 MB"
}

test_linux_redis_counts_toward_memory() {
  _healthy_linux
  write_config "HB_REDIS=on"
  echo "REDIS_PASSWORD=$(printf 'a%.0s' {1..32})" >>"${HOME}/.heisenberg/demo/app.env"
  echo 'MemTotal:        3145728 kB' >"${HB_DOCTOR_MEMINFO}"   # 3 GB
  run "${HB}" doctor
  assert_contains "${OUT}" "about 3200 MB"
}

test_linux_docker_desktop_is_sized_by_its_vm() {
  _healthy_linux
  stub docker 'case "$1" in info) echo "2147483648 4 Docker Desktop" ;; compose) echo "v2.30.1" ;; esac'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "Docker Desktop running"
  assert_contains "${OUT}" "Docker VM memory 2048 MB; a deploy needs about 2816 MB"
  assert_contains "${OUT}" "docker compose 2.30.1"
}

test_linux_few_cpus_warn() {
  _healthy_linux
  write_config "HB_APP_CPUS=4"
  stub docker 'case "$1" in info) echo "16721920000 2 Ubuntu 24.04.1 LTS" ;; compose) echo "2.29.7" ;; esac'
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "this machine has 2 CPUs, below resources.cpus (4)"
}

test_linux_without_a_user_manager_fails() {
  _healthy_linux
  stub systemctl 'case "$*" in "--user show-environment") echo "Failed to connect to bus" >&2; exit 1 ;; *) echo static ;; esac'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "systemctl --user does not answer"
}

test_linux_lingering_off_warns_with_the_fix() {
  _healthy_linux
  stub loginctl 'echo no'
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "lingering is off"
  assert_contains "${OUT}" "fix: loginctl enable-linger $(id -un)"
  run "${HB}" doctor --strict
  assert_rc 1
}

test_linux_clock_out_of_sync_warns() {
  _healthy_linux
  stub timedatectl 'echo no'
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "the clock is not synchronised"
  assert_contains "${OUT}" "sudo timedatectl set-ntp true"
}

test_linux_laptop_warns_that_sleep_takes_the_backend_offline() {
  _healthy_linux
  mkdir -p "${HB_DOCTOR_POWER_SUPPLY}/BAT0"; echo Battery >"${HB_DOCTOR_POWER_SUPPLY}/BAT0/type"
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "this machine has a battery (BAT0)"
  assert_contains "${OUT}" "fix: sudo hb harden --apply --no-sleep"
}

test_linux_laptop_with_sleep_masked_is_fine() {
  _healthy_linux
  mkdir -p "${HB_DOCTOR_POWER_SUPPLY}/BAT0"; echo Battery >"${HB_DOCTOR_POWER_SUPPLY}/BAT0/type"
  stub systemctl 'case "$*" in "--user show-environment") ;; "is-enabled "*) echo masked ;; esac'
  run "${HB}" doctor
  assert_contains "${OUT}" "sleep is off"
  assert_not_contains "${OUT}" "has a battery"
}

test_linux_untested_or_old_distributions_warn() {
  _healthy_linux
  printf '%s\n' 'PRETTY_NAME="Gentoo Linux"' 'ID=gentoo' >"${HB_DOCTOR_OS_RELEASE}"
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "Gentoo Linux (kernel 6.8.0-45-generic, x86_64): untested"
  printf '%s\n' 'PRETTY_NAME="Ubuntu 20.04.6 LTS"' 'ID=ubuntu' 'VERSION_ID="20.04"' >"${HB_DOCTOR_OS_RELEASE}"
  run "${HB}" doctor
  assert_contains "${OUT}" "older than the tested ubuntu 22.04"
  printf '%s\n' 'PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"' 'ID=debian' 'VERSION_ID="12"' >"${HB_DOCTOR_OS_RELEASE}"
  run "${HB}" doctor
  assert_contains "${OUT}" "ok    Debian GNU/Linux 12 (bookworm)"
}

test_linux_busy_port_fails_and_names_the_process() {
  _healthy_linux
  stub lsof 'echo "COMMAND PID"; echo "python3 123"'
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "port 8090 is already in use by python3"
}

test_linux_port_held_by_docker_proxy_for_this_gateway_is_fine() {
  _healthy_linux
  stub lsof 'echo "COMMAND PID"; echo "docker-proxy 1"'
  stub docker 'case "$1" in info) echo "16721920000 8 Ubuntu 24.04.1 LTS" ;; compose) echo "2.29.7" ;; ps) echo "hb-demo-nginx-1" ;; esac'
  run "${HB}" doctor
  assert_rc 0
  assert_contains "${OUT}" "port 8090 held by this app's gateway"
}

test_linux_missing_tools_get_linux_fixes() {
  _healthy_linux
  stub_recording cloudflared
  rm -f "${STUBS}/cloudflared"
  run env HB_CLOUDFLARED_BIN=no-such-cloudflared "${HB}" doctor
  assert_contains "${OUT}" "cloudflared not found"
  assert_contains "${OUT}" "developers.cloudflare.com"
  assert_not_contains "${OUT}" "brew"
}

test_linux_doctor_changes_nothing() {
  _healthy_linux
  local before after
  before="$(find "${HOME}" "${WORK}" -type f | sort | xargs ls -l | checksum)"
  run "${HB}" doctor
  after="$(find "${HOME}" "${WORK}" -type f | sort | xargs ls -l | checksum)"
  assert_eq "${before}" "${after}" "doctor must be read-only"
}
