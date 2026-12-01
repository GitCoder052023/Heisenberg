# hb dash and hb config --json: offline, with no dashboard running.

test_config_json_is_every_setting() {
  write_manifest '{"name": "demo", "domain": "api.example.com",
    "deploy": {"smoke": "curl -fsS \"$HB_SMOKE_URL\" # it'"'"'s \"quoted\" \\ ok"}}'
  run "${HB}" config --json
  assert_rc 0
  run node -e '
    const o = JSON.parse(process.argv[1]);
    const keys = Object.keys(o).filter((k) => k.startsWith("HB_"));
    if (!o.HB_CONFIG_FILE.endsWith("/heisenberg.json")) throw new Error("no manifest path");
    if (o.HB_DASH_PORT !== "8092") throw new Error("dashboard port " + o.HB_DASH_PORT);
    console.log(keys.length, o.HB_SMOKE_CMD);
  ' "${OUT}"
  assert_rc 0
  assert_contains "${OUT}" 'curl -fsS "$HB_SMOKE_URL" # it'"'"'s "quoted" \ ok'
}

test_config_json_escapes_line_breaks() {
  write_manifest '{"name": "demo", "domain": "api.example.com", "envPolicy": {"require": ["A", "B"]}}'
  run "${HB}" config --json
  run node -e 'console.log(JSON.stringify(JSON.parse(process.argv[1]).HB_POLICY_RULES))' "${OUT}"
  assert_eq '"require A\nrequire B"' "${OUT}"
}

test_dashboard_port_must_not_clash() {
  write_config "HB_DASH_PORT=8091"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "used twice: 8091"
}

test_dash_token_is_private_and_made_once() {
  write_config
  run "${HB}" dash token
  assert_rc 0
  local f="${HOME}/.heisenberg/demo/dash.env"
  assert_eq "${f}" "${OUT##*$'\n'}"
  assert_eq "600" "$(stat -f %Lp "${f}")"
  assert_match "$(cat "${f}")" '^HB_DASH_TOKEN=[0-9a-f]{64}$'
  local before; before="$(cat "${f}")"
  run "${HB}" dash token
  assert_eq "${before}" "$(cat "${f}")"
}

test_dash_status_and_login_without_a_server() {
  write_config "HB_DASH_PORT=18692"
  run "${HB}" dash status
  assert_rc 1
  assert_contains "${OUT}" "not running (http://hb.localhost:18692)"
  run "${HB}" dash login
  assert_rc 1
  assert_contains "${OUT}" "Start it: hb dash"
}

test_dash_refuses_a_loose_token_file() {
  write_config
  run "${HB}" dash token
  chmod 644 "${HOME}/.heisenberg/demo/dash.env"
  stub node 'case "$*" in *process.versions.node*) echo 24.0.0 ;; *) echo "should not start" ;; esac'
  run "${HB}" dash start
  assert_rc 1
  assert_contains "${OUT}" "chmod 600"
  assert_not_contains "${OUT}" "should not start"
}

test_dash_needs_a_recent_node() {
  write_config
  stub node 'case "$*" in *process.versions.node*) echo 20.11.1 ;; *) echo started ;; esac'
  run "${HB}" dash start
  assert_rc 1
  assert_contains "${OUT}" "node 20.11.1"
  assert_contains "${OUT}" "22.18.0 or later"
}

test_dash_agent_is_opt_in_and_runs_the_server() {
  write_config
  stub_recording launchctl 'case "$1" in print) exit 1 ;; *) exit 0 ;; esac'
  export HB_LAUNCH_AGENTS="${WORK}/LaunchAgents"
  mkdir -p "${HOME}/.cloudflared" && touch "${HOME}/.cloudflared/hb-demo.yml"
  run "${HB}" agents install
  assert_rc 0
  assert_no_file "${WORK}/LaunchAgents/io.heisenberg.demo.dash.plist"
  run "${HB}" agents install dash
  assert_rc 0
  local p="${WORK}/LaunchAgents/io.heisenberg.demo.dash.plist"
  assert_file "${p}"
  plutil -lint "${p}" >/dev/null || _hb_t_fail "dash plist is invalid"
  assert_contains "$(cat "${p}")" "<string>${HB_HOME}/dashboard/server/main.ts</string>"
  assert_contains "$(cat "${p}")" "<string>$(cd "${WORK}" && pwd)/heisenberg.json</string>"
  assert_file "${HOME}/.heisenberg/demo/dash.env"
  run "${HB}" agents status
  assert_contains "${OUT}" "dash"
}

test_dashboard_ui_is_built_and_committed() {
  assert_file "${HB_HOME}/dashboard/dist/index.html"
}
