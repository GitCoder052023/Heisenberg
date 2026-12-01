# The Linux host layer (systemd user units, nftables, hb harden), against
# stubs and temp files, on either platform: HB_OS=linux selects the Linux code.
# macOS's launchd and pf are in host.test.sh.

# A fake systemd that keeps just enough state to answer the questions hb asks:
# enable --now / disable --now mark a unit active or not; $STUBS/pid.<unit>
# gives a service a pid; $STUBS/nobus makes the user manager unreachable;
# $STUBS/docker-unit makes docker.service exist; $STUBS/linger turns lingering on.
_fake_systemd() {
  stub_recording systemctl '
user=""; [[ "$1" == "--user" ]] && { user=user.; shift; }
case "$1" in
  show-environment) [[ -f "$STUBS/nobus" ]] && exit 1; exit 0 ;;
  enable) [[ "$2" == "--now" ]] && echo active >"$STUBS/active.${user}$3"; exit 0 ;;
  disable) rm -f "$STUBS/active.${user}${3:-$2}"; exit 0 ;;
  is-active)
    if [[ -f "$STUBS/active.${user}$2" ]]; then cat "$STUBS/active.${user}$2"; exit 0; fi
    echo inactive; exit 3 ;;
  is-enabled)
    if [[ -f "$STUBS/enabled.$2" ]]; then cat "$STUBS/enabled.$2"; exit 0; fi
    echo disabled; exit 1 ;;
  show) cat "$STUBS/pid.${@: -1}" 2>/dev/null || echo 0 ;;
  list-unit-files) [[ -f "$STUBS/docker-unit" ]] && echo "docker.service enabled enabled"; exit 0 ;;
esac
exit 0'
  stub_recording loginctl '
case "$1" in
  show-user)
    v=no; [[ -f "$STUBS/linger" ]] && v=yes
    if [[ "$*" == *--value* ]]; then echo "${v}"; else echo "Linger=${v}"; fi ;;
esac'
}

_linux() {
  export HB_OS=linux
  unset XDG_STATE_HOME XDG_CONFIG_HOME DISPLAY WAYLAND_DISPLAY
  write_config "$@"
  _fake_systemd
  stub cloudflared 'exit 0'
  stub docker 'case "$*" in "context inspect"*) echo "unix:///run/user/1500/docker.sock" ;; esac'
  mkdir -p "${HOME}/.cloudflared"
}

_units() { echo "${HOME}/.config/systemd/user"; }
_logs()  { echo "${HOME}/.local/state/heisenberg/demo"; }

# systemd's own checker, where there is one (not on macOS, not in a minimal
# container); it must accept every unit hb renders. It exits 0 even for a key
# it ignores, so any output at all is a failure. A user manager needs a runtime
# directory, which a test has none of.
_systemd_verify() {   # user|system unit-file...
  command -v systemd-analyze >/dev/null || return 0
  local scope="--$1"; shift
  mkdir -p "${WORK}/run" && chmod 700 "${WORK}/run"
  run env XDG_RUNTIME_DIR="${WORK}/run" systemd-analyze "${scope}" verify "$@"
  assert_rc 0
  # verify also loads the machine's own units and reports on them (Ubuntu's
  # xfs_scrub slice, say); only what it says about ours counts.
  local f ours=""
  for f in "$@"; do ours+="$(grep -F "$(basename "${f}")" <<<"${OUT}" || true)"; done
  assert_eq "" "${ours}" "systemd-analyze found a problem in a rendered unit"
}

test_linux_agents_install_renders_user_units_and_enables_them() {
  _linux
  stub_node_reporting 24.0.0
  touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install
  assert_rc 0
  local u; u="$(_units)"
  assert_file "${u}/io.heisenberg.demo.tunnel.service"
  assert_file "${u}/io.heisenberg.demo.watch.service"
  assert_file "${u}/io.heisenberg.demo.watch.timer"
  assert_file "${u}/io.heisenberg.demo.governor.service"
  assert_no_file "${u}/io.heisenberg.demo.dash.service" "the dashboard is opt-in"
  assert_no_file "${u}/io.heisenberg.demo.tunnel.plist"
  local c; c="$(calls systemctl)"
  assert_contains "${c}" "--user daemon-reload"
  assert_contains "${c}" "--user enable --now io.heisenberg.demo.tunnel.service"
  assert_contains "${c}" "--user enable --now io.heisenberg.demo.watch.timer"
  assert_contains "${c}" "--user enable --now io.heisenberg.demo.governor.service"
  assert_not_contains "${c}" "enable --now io.heisenberg.demo.watch.service" "the timer starts the watcher"
  assert_not_contains "$(cat "${STUBS}/launchctl.calls" 2>/dev/null)" "bootstrap"
  [[ -d "$(_logs)" ]] || _hb_t_fail "log directory not created: $(_logs)"

  local t; t="$(cat "${u}/io.heisenberg.demo.tunnel.service")"
  assert_contains "${t}" "ExecStart=\"${STUBS}/cloudflared\" --config \"${HOME}/.cloudflared/hb-demo.yml\" --no-autoupdate tunnel run"
  assert_contains "${t}" "Restart=always"
  assert_contains "${t}" "RestartSec=10"
  assert_contains "${t}" "StandardOutput=append:$(_logs)/tunnel.log"
  assert_contains "${t}" "StandardError=append:$(_logs)/tunnel.log"
  assert_contains "${t}" "WantedBy=default.target"
  _systemd_verify user "${u}"/io.heisenberg.demo.*
}

test_linux_watch_unit_runs_hb_with_this_config_on_the_interval() {
  _linux "HB_WATCH_INTERVAL=300"
  run "${HB}" agents install watch
  assert_rc 0
  local s t manifest
  manifest="$(cd "${WORK}" && pwd)/heisenberg.json"
  s="$(cat "$(_units)/io.heisenberg.demo.watch.service")"
  t="$(cat "$(_units)/io.heisenberg.demo.watch.timer")"
  assert_contains "${s}" "Type=oneshot"
  assert_contains "${s}" "ExecStart=\"${HB_HOME}/bin/hb\" --no-color --config \"${manifest}\" watch"
  assert_contains "${s}" "StandardOutput=append:$(_logs)/watch.log"
  assert_contains "${s}" "StandardError=append:$(_logs)/watch.log"
  assert_contains "${t}" "OnUnitActiveSec=300s"
  assert_contains "${t}" "OnBootSec="
  assert_contains "${t}" "Unit=io.heisenberg.demo.watch.service"
  assert_contains "${t}" "WantedBy=timers.target"
  # The PATH the watcher runs with: the tools' own directories, then the system's.
  local path; path="$(sed -n 's/^Environment="PATH=\(.*\)"$/\1/p' <<<"${s}")"
  assert_contains ":${path}:" ":${STUBS}:" "the directory of the tools hb calls"
  assert_match "${path}" ":/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin$" "Linux's system directories"
}

test_linux_governor_unit_gets_the_sizing_and_dockers_socket() {
  _linux "HB_APP_CPUS=3.5" "HB_APP_MEMORY=3g"
  stub_node_reporting 24.0.0
  run "${HB}" agents install governor
  assert_rc 0
  local g; g="$(cat "$(_units)/io.heisenberg.demo.governor.service")"
  assert_contains "${g}" 'Environment="HB_APP_CPUS=3.5"'
  assert_contains "${g}" 'Environment="HB_APP_MEMORY=3g"'
  assert_contains "${g}" 'Environment="HB_COMPOSE_PROJECT=hb-demo"'
  assert_contains "${g}" "Environment=\"HB_STATE=${HOME}/.heisenberg/demo/state\""
  assert_contains "${g}" 'Environment="DOCKER_SOCKET=/run/user/1500/docker.sock"' "the socket of the current docker context"
  assert_contains "${g}" "host/governor/governor.mjs\""
  assert_contains "${g}" "StandardOutput=append:$(_logs)/governor.log"
  assert_contains "${g}" "Restart=always"
}

test_linux_dash_unit_is_opt_in_and_survives_its_detached_deploys() {
  _linux
  run "${HB}" agents install dash
  assert_rc 0
  local d; d="$(cat "$(_units)/io.heisenberg.demo.dash.service")"
  assert_contains "${d}" "\"${HB_HOME}/dashboard/server/main.ts\" --config \"$(cd "${WORK}" && pwd)/heisenberg.json\""
  assert_contains "${d}" "Restart=always"
  assert_contains "${d}" "RestartSec=10"
  assert_contains "${d}" "KillMode=process"
  assert_contains "${d}" "StandardOutput=append:$(_logs)/dash.log"
  assert_contains "$(calls systemctl)" "--user enable --now io.heisenberg.demo.dash.service"
  assert_file "${HOME}/.heisenberg/demo/dash.env"
  _systemd_verify user "$(_units)/io.heisenberg.demo.dash.service"
}

test_linux_units_quote_paths_with_spaces_and_percent_signs() {
  _linux
  mkdir -p "${WORK}/my app%1"
  mv "${WORK}/heisenberg.json" "${WORK}/my app%1/heisenberg.json"
  run "${HB}" --config "${WORK}/my app%1/heisenberg.json" agents install watch
  assert_rc 0
  assert_contains "$(cat "$(_units)/io.heisenberg.demo.watch.service")" \
    "--config \"$(cd "${WORK}" && pwd)/my app%%1/heisenberg.json\" watch"
}

test_linux_agents_status_mirrors_macos() {
  _linux
  touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install tunnel watch
  assert_rc 0
  echo 4242 >"${STUBS}/pid.io.heisenberg.demo.tunnel.service"
  run "${HB}" agents status
  assert_rc 0
  assert_match "${OUT}" "tunnel +running \(pid 4242\)"
  assert_match "${OUT}" "watch +loaded \(runs every 120s; idle between polls is normal\)"
  assert_match "${OUT}" "governor +not installed"
  assert_match "${OUT}" "dash +not installed"
  echo activating >"${STUBS}/active.user.io.heisenberg.demo.tunnel.service"
  run "${HB}" agents status tunnel
  assert_contains "${OUT}" "loaded, restarting (see $(_logs)/tunnel.log)"
  rm -f "${STUBS}/active.user.io.heisenberg.demo.tunnel.service"
  run "${HB}" agents status tunnel
  assert_contains "${OUT}" "installed but not loaded (inactive) (hb agents install tunnel"
}

test_linux_agents_uninstall_removes_the_units() {
  _linux
  run "${HB}" agents install watch
  run "${HB}" agents uninstall watch
  assert_rc 0
  assert_no_file "$(_units)/io.heisenberg.demo.watch.service"
  assert_no_file "$(_units)/io.heisenberg.demo.watch.timer"
  assert_contains "$(calls systemctl)" "--user disable --now io.heisenberg.demo.watch.timer"
  run "${HB}" agents status watch
  assert_contains "${OUT}" "not installed"
}

test_linux_reinstalling_a_running_agent_restarts_it() {
  _linux
  touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install tunnel
  assert_not_contains "$(calls systemctl)" "restart"
  run "${HB}" agents install tunnel
  assert_rc 0
  assert_contains "$(calls systemctl)" "--user restart io.heisenberg.demo.tunnel.service"
}

test_linux_install_says_how_to_turn_lingering_on() {
  _linux
  run "${HB}" agents install watch
  assert_rc 0
  assert_contains "${OUT}" "lingering is off"
  assert_contains "${OUT}" "sudo loginctl enable-linger"
  assert_not_contains "$(calls loginctl)" "enable-linger" "hb never changes lingering itself"
  touch "${STUBS}/linger"
  run "${HB}" agents install watch
  assert_rc 0
  assert_not_contains "${OUT}" "lingering is off"
}

test_linux_install_explains_an_unreachable_user_manager() {
  _linux
  touch "${STUBS}/nobus"
  run "${HB}" agents install watch
  assert_rc 1
  assert_contains "${OUT}" "cannot reach your systemd user manager"
  assert_contains "${OUT}" "not through su or sudo"
}

test_linux_agents_need_systemd() {
  _linux
  export HB_SYSTEMCTL_BIN=/nonexistent/systemctl
  run "${HB}" agents status
  assert_rc 1
  assert_contains "${OUT}" "systemd"
}

test_linux_tunnel_agent_needs_tunnel_setup_first() {
  _linux
  run "${HB}" agents install tunnel
  assert_rc 1
  assert_contains "${OUT}" "hb tunnel setup first"
}

test_linux_pause_and_resume_go_through_the_tunnel_unit() {
  _linux
  touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install tunnel
  run "${HB}" pause
  assert_rc 0
  assert_contains "${OUT}" "no longer reaches this machine"
  assert_contains "$(calls systemctl)" "--user disable --now io.heisenberg.demo.tunnel.service"
  assert_file "${HOME}/.heisenberg/demo/state/offline"
  : >"${STUBS}/systemctl.calls"
  stub curl 'echo "{\"status\":200,\"readyConnections\":4}"'
  run "${HB}" resume
  assert_rc 0
  assert_contains "${OUT}" "tunnel connected"
  assert_contains "$(calls systemctl)" "--user enable --now io.heisenberg.demo.tunnel.service"
  assert_no_file "${HOME}/.heisenberg/demo/state/offline"
}

_linux_fw() {
  _linux
  export HB_FIREWALL_TEST=1 HB_NFT_BIN=nft HB_SYSTEMD_SYSTEM_DIR="${WORK}/system" HB_NFT_RULES_DIR="${WORK}/nft"
  mkdir -p "${WORK}/system"
  stub_recording nft '
case "$*" in
  "list table inet "*) [[ -f "$STUBS/nft-loaded" ]] ;;
  "-c -f "*) exit 0 ;;
  "-f "*) touch "$STUBS/nft-loaded" ;;
  "delete table inet "*) rm -f "$STUBS/nft-loaded" ;;
esac'
}

test_linux_firewall_apply_status_and_revert() {
  _linux_fw
  run "${HB}" firewall status
  assert_rc 0
  assert_contains "${OUT}" "inet io_heisenberg_demo: not loaded"
  run "${HB}" firewall apply
  assert_rc 0
  run "${HB}" firewall apply
  assert_rc 0
  local rules="${WORK}/nft/io.heisenberg.demo.nft" unit="${WORK}/system/io.heisenberg.demo.firewall.service"
  assert_file "${rules}"
  assert_file "${unit}"
  local r; r="$(cat "${rules}")"
  assert_contains "${r}" "table inet io_heisenberg_demo {"
  assert_contains "${r}" "delete table inet io_heisenberg_demo" "re-applying replaces the table"
  assert_contains "${r}" "type filter hook prerouting priority -300; policy accept;"
  assert_contains "${r}" 'iifname "lo" return'
  assert_contains "${r}" "tcp dport { 8090, 8091, 20241, 3000, 9090, 9093 } drop"
  assert_contains "${r}" "udp dport { 8090, 8091, 20241, 3000, 9090, 9093 } drop"
  local u; u="$(cat "${unit}")"
  assert_contains "${u}" "ExecStart=\"${STUBS}/nft\" -f \"${rules}\""
  assert_contains "${u}" "ExecStop=\"${STUBS}/nft\" delete table inet io_heisenberg_demo"
  assert_contains "${u}" "Type=oneshot"
  assert_contains "${u}" "WantedBy=sysinit.target"
  local c; c="$(calls nft)"
  assert_contains "${c}" "-c -f ${rules}" "checked before it is loaded"
  assert_contains "${c}" "-f ${rules}"
  assert_contains "$(calls systemctl)" "enable --now io.heisenberg.demo.firewall.service"
  assert_not_contains "$(calls systemctl)" "--user enable --now io.heisenberg.demo.firewall" "a system unit, not a user one"
  _systemd_verify system "${unit}"

  echo enabled >"${STUBS}/enabled.io.heisenberg.demo.firewall.service"
  run "${HB}" firewall status
  assert_contains "${OUT}" "inet io_heisenberg_demo: loaded"
  assert_contains "${OUT}" "${unit} (enabled)"

  run "${HB}" firewall revert
  assert_rc 0
  assert_no_file "${rules}"
  assert_no_file "${unit}"
  assert_contains "$(calls systemctl)" "disable --now io.heisenberg.demo.firewall.service"
  assert_contains "$(calls nft)" "delete table inet io_heisenberg_demo"
  assert_no_file "${STUBS}/nft-loaded"
}

test_linux_firewall_apply_needs_root() {
  _linux_fw
  unset HB_FIREWALL_TEST
  run "${HB}" firewall apply
  assert_rc 1
  assert_contains "${OUT}" "needs root"
  assert_no_file "${WORK}/nft/io.heisenberg.demo.nft"
}

test_linux_firewall_table_follows_the_agent_prefix() {
  _linux_fw
  write_config "HB_AGENT_PREFIX=com.example.shop-api"
  run "${HB}" firewall apply
  assert_rc 0
  assert_contains "$(cat "${WORK}/nft/com.example.shop-api.nft")" "table inet com_example_shop_api {"
  assert_file "${WORK}/system/com.example.shop-api.firewall.service"
}

_linux_harden() {
  export HB_OS=linux
  _fake_systemd
  stub_recording timedatectl 'case "$1" in show) echo no ;; esac'
}

test_linux_harden_without_apply_changes_nothing() {
  _linux_harden
  touch "${STUBS}/docker-unit"
  export USER=alice
  run "${HB}" harden
  assert_rc 0
  assert_contains "${OUT}" "would run: timedatectl set-ntp true"
  assert_contains "${OUT}" "would run: systemctl enable docker.service"
  assert_contains "${OUT}" "would run: loginctl enable-linger alice"
  assert_match "${OUT}" "time sync \(NTP\) +no"
  assert_match "${OUT}" "Docker starts at boot +disabled"
  assert_not_contains "${OUT}" "mask" "sleep is left alone unless asked"
  assert_not_contains "${OUT}" "pmset"
  assert_not_contains "$(calls timedatectl)" "set-ntp"
  assert_not_contains "$(calls systemctl)" "enable docker"
  assert_not_contains "$(calls systemctl)" "mask"
  assert_not_contains "$(calls loginctl)" "enable-linger"
}

test_linux_harden_apply_sets_each_setting() {
  _linux_harden
  touch "${STUBS}/docker-unit"
  export HB_HARDEN_TEST=1 SUDO_USER=alice
  run "${HB}" harden --apply --no-sleep
  assert_rc 0
  assert_contains "$(calls timedatectl)" "set-ntp true"
  assert_contains "$(calls systemctl)" "enable docker.service"
  assert_contains "$(calls loginctl)" "enable-linger alice" "lingering for the account that called sudo"
  assert_contains "$(calls systemctl)" "mask sleep.target suspend.target hibernate.target hybrid-sleep.target"
  assert_not_contains "${OUT}" "nothing changed"
}

test_linux_harden_without_docker_service_or_as_root() {
  _linux_harden
  export USER=root
  unset SUDO_USER
  run "${HB}" harden --no-sleep
  assert_rc 0
  assert_match "${OUT}" "Docker starts at boot +n/a"
  assert_match "${OUT}" "lingering +n/a"
  assert_contains "${OUT}" "would run: systemctl mask sleep.target"
  assert_not_contains "${OUT}" "enable docker"
}

test_linux_harden_apply_needs_root() {
  _linux_harden
  run "${HB}" harden --apply
  assert_rc 1
  assert_contains "${OUT}" "needs root"
}

# A dashboard that answers, as far as hb dash login can tell.
_fake_dashboard() {
  stub curl 'case "$*" in
  *api/session*) exit 0 ;;
  *api/login-codes*) cat >/dev/null; echo "{\"url\":\"http://hb.localhost:18692/login?code=abc123\"}" ;;
  *) exit 7 ;;
esac'
}

test_linux_dash_login_prints_the_link_without_a_desktop() {
  _linux "HB_DASH_PORT=18692"
  _fake_dashboard
  stub_recording xdg-open 'exit 0'
  run "${HB}" dash login
  assert_rc 0
  assert_contains "${OUT}" "http://hb.localhost:18692/login?code=abc123"
  assert_contains "${OUT}" "ssh -L 18692:127.0.0.1:18692"
  assert_eq "" "$(calls xdg-open)" "no browser without a display"
}

test_linux_dash_login_opens_the_desktop_browser() {
  _linux "HB_DASH_PORT=18692"
  _fake_dashboard
  stub_recording xdg-open 'exit 0'
  export DISPLAY=:0
  run "${HB}" dash login
  assert_rc 0
  assert_contains "${OUT}" "opened hb.localhost:18692"
  assert_contains "$(calls xdg-open)" "http://hb.localhost:18692/login?code=abc123"
}

test_linux_dash_login_print_option() {
  _linux "HB_DASH_PORT=18692"
  _fake_dashboard
  export DISPLAY=:0
  run "${HB}" dash login --print
  assert_rc 0
  assert_eq "http://hb.localhost:18692/login?code=abc123" "${OUT}"
}

test_linux_mcp_config_path_has_no_homebrew() {
  _linux
  run "${HB}" mcp config
  assert_rc 0
  local path; path="$(sed -n 's/.*"PATH": "\([^"]*\)".*/\1/p' <<<"${OUT}")"
  local node_dir; node_dir="$(dirname "$(command -v node)")"
  assert_contains ":${path}:" ":${node_dir}:" "node's own directory"
  assert_match "${path}" "(^|:)/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin$"
  assert_not_contains "${path#"${node_dir}:"}" "homebrew"
}

test_linux_status_says_how_to_start_docker() {
  _linux
  stub docker 'exit 1'
  run "${HB}" status
  assert_rc 1
  assert_contains "${OUT}" "NOT RUNNING (sudo systemctl start docker"
}

test_linux_logs_and_units_live_in_the_xdg_directories() {
  _linux
  export XDG_STATE_HOME="${HOME}/state" XDG_CONFIG_HOME="${HOME}/conf"
  run "${HB}" agents install watch
  assert_rc 0
  assert_file "${HOME}/conf/systemd/user/io.heisenberg.demo.watch.timer"
  assert_contains "$(cat "${HOME}/conf/systemd/user/io.heisenberg.demo.watch.service")" \
    "StandardOutput=append:${HOME}/state/heisenberg/demo/watch.log"
}

# --- Docker Engine: containers reach the host at the bridge address ------------------

test_engine_admin_port_is_also_on_the_bridge_address() {
  export HB_OS=linux HB_CONTAINER_HOST_IP=172.17.0.1
  write_config
  mkdir -p "${HOME}/.heisenberg/demo" && ( umask 077; : >"${HOME}/.heisenberg/demo/app.env" )
  run "${HB}" render
  assert_rc 0
  local compose; compose="$(cat "${HOME}/.heisenberg/demo/config/compose.yml")"
  assert_contains "${compose}" '- "127.0.0.1:8090:8080"'
  assert_contains "${compose}" '- "127.0.0.1:8091:8081"'
  assert_contains "${compose}" '- "172.17.0.1:8091:8081"'
  assert_not_contains "${compose}" '172.17.0.1:8090' "the public gateway port stays on the loopback"
}

test_desktop_and_macos_keep_the_loopback_only() {
  export HB_OS=linux HB_CONTAINER_HOST_IP=""
  write_config
  mkdir -p "${HOME}/.heisenberg/demo" && ( umask 077; : >"${HOME}/.heisenberg/demo/app.env" )
  run "${HB}" render
  assert_eq "2" "$(grep -cE '^      - "[0-9.]+:[0-9]+:808[01]"' "${HOME}/.heisenberg/demo/config/compose.yml")"
}

test_engine_bridge_address_comes_from_docker_and_skips_desktop() {
  unset HB_CONTAINER_HOST_IP
  stub docker 'case "$*" in "info -f {{.OperatingSystem}}") echo "Ubuntu 24.04 LTS" ;; network\ inspect\ bridge*) echo 172.18.0.1 ;; esac'
  run bash -c "HB_OS=linux; source '${HB_HOME}/lib/core.sh'; hb_container_host_ip"
  assert_eq "172.18.0.1" "${OUT}"
  stub docker 'case "$*" in "info -f {{.OperatingSystem}}") echo "Docker Desktop" ;; *) echo 172.18.0.1 ;; esac'
  run bash -c "HB_OS=linux; source '${HB_HOME}/lib/core.sh'; hb_container_host_ip"
  assert_eq "" "${OUT}"
  run bash -c "HB_OS=darwin; source '${HB_HOME}/lib/core.sh'; hb_container_host_ip"
  assert_eq "" "${OUT}"
}

test_engine_tunnel_metrics_bind_where_containers_reach_and_are_read_back() {
  export HB_OS=linux HB_CONTAINER_HOST_IP=172.17.0.1 HB_TUNNEL_DIR="${HOME}/.cloudflared"
  write_config
  mkdir -p "${HOME}/.cloudflared"
  printf 'tunnel: x\nmetrics: 172.17.0.1:20241\n' >"${HOME}/.cloudflared/hb-demo.yml"
  stub_recording curl 'echo "{\"readyConnections\":4}"'
  run bash -c "set -euo pipefail; source '${HB_HOME}/lib/core.sh'; source '${HB_HOME}/lib/config.sh'
    hb_load_config '${WORK}/heisenberg.json'; hb_use host
    echo \"addr=\$(hb_tunnel_metrics_addr) ready=\$(hb_tunnel_ready_connections)\""
  assert_rc 0
  assert_contains "${OUT}" "addr=172.17.0.1 ready=4"
  assert_contains "$(calls curl)" "http://172.17.0.1:20241/ready"
}
