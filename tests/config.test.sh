# Loading, precedence and validation of heisenberg.env.

test_minimal_config_is_valid() {
  write_config
  run "${HB}" config --check
  assert_rc 0
  assert_contains "${OUT}" "configuration is valid"
}

test_defaults_fill_in_unset_values() {
  write_config
  run "${HB}" config --get HB_GATEWAY_PORT
  assert_eq "8090" "${OUT}"
  run "${HB}" config --get HB_ROOT
  assert_eq "${HOME}/.heisenberg/demo" "${OUT}"
  run "${HB}" config --get HB_COMPOSE_PROJECT
  assert_eq "hb-demo" "${OUT}"
}

test_file_overrides_defaults() {
  write_config "HB_GATEWAY_PORT=9100"
  run "${HB}" config --get HB_GATEWAY_PORT
  assert_eq "9100" "${OUT}"
}

test_environment_overrides_file() {
  write_config "HB_SOAK_SECONDS=90"
  HB_SOAK_SECONDS=5 run "${HB}" config --get HB_SOAK_SECONDS
  assert_eq "5" "${OUT}"
}

test_derived_paths_follow_the_app_name() {
  write_config "HB_APP_NAME=shop-api"
  run "${HB}" config --get HB_ENV_FILE
  assert_eq "${HOME}/.heisenberg/shop-api/app.env" "${OUT}"
}

test_github_repo_from_https_url() {
  write_config "HB_GIT_URL=https://github.com/acme/shop.git"
  run "${HB}" config --get HB_GITHUB_REPO
  assert_eq "acme/shop" "${OUT}"
}

test_github_repo_from_ssh_url() {
  write_config "HB_GIT_URL=git@github.com:acme/shop.git"
  run "${HB}" config --get HB_GITHUB_REPO
  assert_eq "acme/shop" "${OUT}"
}

test_github_repo_empty_for_other_hosts() {
  write_config "HB_GIT_URL=https://gitlab.com/acme/shop.git"
  run "${HB}" config --get HB_GITHUB_REPO
  assert_eq "" "${OUT}"
}

test_explicit_config_flag() {
  mkdir -p "${WORK}/elsewhere"
  printf 'HB_APP_NAME=other\nHB_SERVER_NAME=x.example.org\n' >"${WORK}/elsewhere/h.env"
  run "${HB}" --config "${WORK}/elsewhere/h.env" config --get HB_APP_NAME
  assert_eq "other" "${OUT}"
}

test_hb_config_env_variable() {
  printf 'HB_APP_NAME=fromenv\nHB_SERVER_NAME=x.example.org\n' >"${WORK}/e.env"
  HB_CONFIG="${WORK}/e.env" run "${HB}" config --get HB_APP_NAME
  assert_eq "fromenv" "${OUT}"
}

test_missing_required_settings_are_all_reported() {
  : >"${WORK}/heisenberg.env"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "HB_APP_NAME is required"
  assert_contains "${OUT}" "HB_SERVER_NAME is required"
}

_bad() {   # line expected-message
  write_config "$1"
  run "${HB}" config --check
  assert_rc 1 "config with $1 should be invalid"
  assert_contains "${OUT}" "$2"
}

test_rejects_bad_app_name()      { _bad "HB_APP_NAME=My_App" "HB_APP_NAME='My_App'"; }
test_rejects_bad_hostname()      { _bad "HB_SERVER_NAME=localhost" "lowercase hostname"; }
test_rejects_bad_port()          { _bad "HB_GATEWAY_PORT=70000" "between 1 and 65535"; }
test_rejects_duplicate_ports()   { _bad "HB_ADMIN_PORT=8090" "used twice: 8090"; }
test_rejects_bad_rate()          { _bad "HB_RATE=lots" "50r/s"; }
test_rejects_bad_memory()        { _bad "HB_APP_MEMORY=2GB" "512m or 2g"; }
test_rejects_bad_onoff()         { _bad "HB_REDIS=maybe" "'on' or 'off'"; }
test_rejects_relative_paths()    { _bad "HB_ROOT=relative/dir" "absolute path"; }
test_rejects_spaces_in_paths()   { _bad "HB_ROOT='/tmp/with space'" "may not contain spaces"; }
test_rejects_hook_path_without_slash() { _bad "HB_HOOK_PATHS=webhook" "must start with /"; }
test_rejects_weird_chars_in_paths()    { _bad "HB_BLOCKED_PREFIXES='/a;b'" "may contain only"; }
test_rejects_bad_subnet()        { _bad "HB_SUBNET=10.0.0.0" "IPv4 CIDR"; }
test_rejects_min_above_max_cpus(){ _bad "HB_APP_CPUS_MIN=4" "above HB_APP_CPUS"; }
test_rejects_quote_in_csp()      { _bad "HB_CSP='default-src \"self\"'" "double quotes"; }
test_rejects_too_few_images()    { _bad "HB_IMAGE_KEEP=1" "at least 2"; }
test_rejects_fast_polling()      { _bad "HB_WATCH_INTERVAL=5" "every 30 seconds"; }
test_ci_gate_needs_check_name()  { _bad "HB_CI_GATE=required" "needs HB_CI_CHECK_NAME"; }

test_ci_gate_needs_github_repo() {
  write_config "HB_GIT_URL=https://gitlab.com/a/b.git" "HB_CI_GATE=required" "HB_CI_CHECK_NAME=ci"
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "needs a GitHub repository"
}

test_ci_gate_with_everything_is_valid() {
  write_config "HB_CI_GATE=required" "HB_CI_CHECK_NAME='Deploy gate'"
  run "${HB}" config --check
  assert_rc 0
}

test_get_rejects_unknown_setting() {
  write_config
  run "${HB}" config --get HB_NOPE
  assert_rc 1
}

test_every_default_is_documented_once() {
  local dupes
  dupes="$(grep -oE '^HB_[A-Z0-9_]+=' "${HB_HOME}/lib/defaults.env" | sort | uniq -d)"
  assert_eq "" "${dupes}" "settings defined twice in defaults.env"
}

test_print_lists_every_setting() {
  write_config
  run "${HB}" config
  local n_keys n_lines
  n_keys="$(grep -oE '^HB_[A-Z0-9_]+=' "${HB_HOME}/lib/defaults.env" | wc -l | tr -d ' ')"
  n_lines="$(grep -c '^HB_' <<<"${OUT}")"
  assert_eq "${n_keys}" "${n_lines}"
}
