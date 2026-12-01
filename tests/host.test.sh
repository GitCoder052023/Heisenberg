# The host layer, against stubs and temp files: nothing on this Mac changes.

# These are the launchd agents and pf: macOS's, exercised on either platform
# with stubs. The systemd and nftables ones are in linux.test.sh.
_host() {
  export HB_OS=darwin
  write_config "$@"
  stub_recording launchctl 'case "$1" in print) exit 1 ;; *) exit 0 ;; esac'
  export HB_AGENTS_DIR="${WORK}/LaunchAgents"
  mkdir -p "${HOME}/.cloudflared"
}

test_agents_install_all_three_valid_plists() {
  _host
  touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install
  assert_rc 0
  local a
  for a in tunnel watch governor; do
    assert_file "${WORK}/LaunchAgents/io.heisenberg.demo.${a}.plist"
    if command -v plutil >/dev/null; then plutil -lint "${WORK}/LaunchAgents/io.heisenberg.demo.${a}.plist" >/dev/null || _hb_t_fail "${a} plist is invalid"; fi
  done
  assert_contains "$(calls launchctl)" "bootstrap gui/$(id -u) ${WORK}/LaunchAgents/io.heisenberg.demo.tunnel.plist"
}

test_watch_agent_runs_hb_with_this_config_on_the_interval() {
  _host "HB_WATCH_INTERVAL=300"
  run "${HB}" agents install watch
  assert_rc 0
  local p; p="$(cat "${WORK}/LaunchAgents/io.heisenberg.demo.watch.plist")"
  assert_contains "${p}" "<string>${HB_HOME}/bin/hb</string>"
  assert_contains "${p}" "<string>$(cd "${WORK}" && pwd)/heisenberg.json</string>"
  assert_contains "${p}" "<integer>300</integer>"
}

test_governor_agent_gets_the_sizing() {
  _host "HB_APP_CPUS=3.5" "HB_APP_MEMORY=3g"
  stub_node_reporting 24.0.0
  run "${HB}" agents install governor
  assert_rc 0
  local p; p="$(cat "${WORK}/LaunchAgents/io.heisenberg.demo.governor.plist")"
  assert_contains "${p}" "<string>3.5</string>"
  assert_contains "${p}" "<string>3g</string>"
  assert_contains "${p}" "<string>hb-demo</string>"
  assert_contains "${p}" "host/governor/governor.mjs</string>"
}

test_tunnel_agent_needs_tunnel_setup_first() {
  _host
  run "${HB}" agents install tunnel
  assert_rc 1
  assert_contains "${OUT}" "hb tunnel setup first"
}

test_agents_uninstall() {
  _host
  run "${HB}" agents install watch
  run "${HB}" agents uninstall watch
  assert_rc 0
  assert_no_file "${WORK}/LaunchAgents/io.heisenberg.demo.watch.plist"
  assert_contains "$(calls launchctl)" "bootout gui/$(id -u)/io.heisenberg.demo.watch"
}

test_agents_reject_unknown_names() {
  _host
  run "${HB}" agents install frobber
  assert_rc 1
  assert_contains "${OUT}" "unknown agent"
}

test_tunnel_setup_needs_a_cloudflare_login() {
  _host
  stub cloudflared 'exit 0'
  run "${HB}" tunnel setup
  assert_rc 1
  assert_contains "${OUT}" "cloudflared tunnel login"
}

test_tunnel_setup_creates_config_and_routes_dns() {
  _host
  touch "${HOME}/.cloudflared/cert.pem"
  local id="6f1c2b4a-1111-2222-3333-444455556666"
  echo '{}' >"${HOME}/.cloudflared/${id}.json"; chmod 644 "${HOME}/.cloudflared/${id}.json"
  stub_recording cloudflared "case \"\$*\" in
    'tunnel list --output json') echo '[{\"id\":\"${id}\",\"name\":\"demo-mac\",\"connections\":[{\"id\":\"x\"}]}]' ;;
  esac"
  stub curl 'exit 7'
  run "${HB}" tunnel setup
  assert_rc 0
  local conf; conf="$(cat "${HOME}/.cloudflared/hb-demo.yml")"
  assert_contains "${conf}" "tunnel: ${id}"
  assert_contains "${conf}" "hostname: api.example.com"
  assert_contains "${conf}" "service: http://127.0.0.1:8090"
  assert_contains "${conf}" 'edge-ip-version: "4"'
  assert_not_contains "${conf}" "httpHostHeader:"
  assert_contains "$(calls cloudflared)" "tunnel route dns --overwrite-dns demo-mac api.example.com"
  assert_eq "600" "$(file_mode "${HOME}/.cloudflared/${id}.json")" "tunnel credentials must be private"
}

test_firewall_apply_is_idempotent_and_revertible() {
  _host
  export HB_FIREWALL_TEST=1 HB_PF_CONF="${WORK}/pf.conf" HB_PF_ANCHORS="${WORK}/anchors" HB_LAUNCH_DAEMONS="${WORK}/daemons"
  mkdir -p "${WORK}/daemons"
  echo 'scrub-anchor "com.apple/*"' >"${WORK}/pf.conf"
  stub_recording pfctl 'exit 0'; export HB_PFCTL_BIN=pfctl
  run "${HB}" firewall apply
  assert_rc 0
  run "${HB}" firewall apply
  assert_eq "1" "$(grep -c '^anchor "io.heisenberg.demo"' "${WORK}/pf.conf")" "declared once"
  assert_contains "$(cat "${WORK}/anchors/io.heisenberg.demo")" "port { 8090, 8091, 20241, 3000, 9090, 9093 }"
  assert_contains "$(cat "${WORK}/anchors/io.heisenberg.demo")" "on ! lo0"
  assert_file "${WORK}/pf.conf.pre-heisenberg-io.heisenberg.demo"
  assert_file "${WORK}/daemons/io.heisenberg.demo.pf.plist"
  run "${HB}" firewall revert
  assert_rc 0
  assert_eq 'scrub-anchor "com.apple/*"' "$(cat "${WORK}/pf.conf")"
  assert_no_file "${WORK}/anchors/io.heisenberg.demo"
}

test_firewall_apply_needs_root() {
  _host
  run "${HB}" firewall apply
  assert_rc 1
  assert_contains "${OUT}" "needs root"
}

test_harden_without_apply_changes_nothing() {
  export HB_OS=darwin
  stub_recording pmset 'echo " autorestart          0"; echo " womp                 0"'
  stub_recording defaults 'exit 1'
  run "${HB}" harden
  assert_rc 0
  assert_contains "${OUT}" "would run: pmset -a autorestart 1"
  assert_not_contains "${OUT}" "pmset -a sleep 0"
  assert_not_contains "$(calls pmset)" "-a"
}

test_harden_never_touches_sleep_unless_asked() {
  export HB_OS=darwin
  stub pmset 'echo " sleep 10"'
  run "${HB}" harden --no-sleep
  assert_contains "${OUT}" "pmset -a sleep 0"
}

test_harden_apply_needs_root() {
  export HB_OS=darwin
  run "${HB}" harden --apply
  assert_rc 1
  assert_contains "${OUT}" "needs root"
}

test_pause_stops_the_tunnel_and_marks_offline() {
  _host
  run "${HB}" pause
  assert_rc 0
  assert_file "${HOME}/.heisenberg/demo/state/offline"
  assert_contains "$(calls launchctl)" "bootout gui/$(id -u)/io.heisenberg.demo.tunnel"
  mkdir -p "${HOME}/.heisenberg/demo/repo/.git"
  run "${HB}" watch
  assert_contains "${OUT}" "offline (hb pause); skipping"
}

test_resume_reloads_the_tunnel_and_clears_offline() {
  _host
  touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install tunnel
  run "${HB}" pause
  stub curl 'echo "{\"status\":200,\"readyConnections\":4}"'
  run "${HB}" resume
  assert_rc 0
  assert_contains "${OUT}" "tunnel connected"
  assert_no_file "${HOME}/.heisenberg/demo/state/offline"
}

test_pause_tells_the_edge_worker_when_on() {
  _host "HB_EDGE=on" "HB_EDGE_ZONE=example.com"
  mkdir -p "${HOME}/.heisenberg/demo"; ( umask 077; echo "HB_EDGE_TOKEN=tok123" >"${HOME}/.heisenberg/demo/edge.env" )
  stub_recording curl 'echo 200'
  run "${HB}" pause
  assert_rc 0
  assert_contains "$(calls curl)" "Authorization: Bearer tok123"
  assert_contains "$(calls curl)" "https://api.example.com/__heisenberg/state"
  assert_contains "$(calls curl)" '"action":"pause"'
}

test_edge_init_makes_a_private_token_once() {
  write_config
  run "${HB}" edge init
  assert_rc 0
  local f="${HOME}/.heisenberg/demo/edge.env"
  assert_eq "600" "$(file_mode "${f}")"
  assert_match "$(cat "${f}")" '^HB_EDGE_TOKEN=[0-9a-f]{64}$'
  local first; first="$(cat "${f}")"
  run "${HB}" edge init
  assert_eq "${first}" "$(cat "${f}")" "init must not rotate an existing token"
}

test_edge_render_writes_a_worker_project() {
  write_config "HB_EDGE_ZONE=example.com" "HB_EDGE_KV_ID=0123456789abcdef0123456789abcdef"
  run "${HB}" edge render
  assert_rc 0
  local t; t="$(cat "${HOME}/.heisenberg/demo/edge/wrangler.toml")"
  assert_contains "${t}" 'pattern = "api.example.com/*", zone_name = "example.com"'
  assert_contains "${t}" 'id = "0123456789abcdef0123456789abcdef"'
  assert_contains "${t}" 'crons = ["*/5 * * * *"]'
  assert_file "${HOME}/.heisenberg/demo/edge/worker.js"
}

test_edge_zone_must_contain_the_hostname() {
  write_config "HB_EDGE=on" "HB_EDGE_ZONE=other.com"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "is not in edge.zone"
}

test_verify_reports_docker_down() {
  write_config
  stub docker 'exit 1'
  run "${HB}" verify
  assert_rc 1
  assert_contains "${OUT}" "Docker is not running"
}

test_governor_policy_unit_tests() {
  command -v node >/dev/null || return 0
  run node --test "${HB_HOME}/host/governor/policy.test.mjs"
  assert_rc 0
}

test_edge_worker_parses() {
  command -v node >/dev/null || return 0
  run node --check "${HB_HOME}/edge/worker.js"
  assert_rc 0
}
