# Loading, precedence and validation of heisenberg.json.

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
  printf '{"name": "other", "domain": "x.example.org"}\n' >"${WORK}/elsewhere/h.json"
  run "${HB}" --config "${WORK}/elsewhere/h.json" config --get HB_APP_NAME
  assert_eq "other" "${OUT}"
}

test_hb_config_env_variable() {
  printf '{"name": "fromenv", "domain": "x.example.org"}\n' >"${WORK}/e.json"
  HB_CONFIG="${WORK}/e.json" run "${HB}" config --get HB_APP_NAME
  assert_eq "fromenv" "${OUT}"
}

test_missing_required_settings_are_all_reported() {
  write_manifest '{}'
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "name is required"
  assert_contains "${OUT}" "domain is required"
}

_bad() {   # line expected-message
  write_config "$1"
  run "${HB}" config --check
  assert_rc 1 "config with $1 should be invalid"
  assert_contains "${OUT}" "$2"
}

test_rejects_bad_app_name()      { _bad "HB_APP_NAME=My_App" "name='My_App'"; }
test_rejects_bad_hostname()      { _bad "HB_SERVER_NAME=localhost" "lowercase hostname"; }
test_rejects_bad_port()          { _bad "HB_GATEWAY_PORT=70000" "between 1 and 65535"; }
test_rejects_duplicate_ports()   { _bad "HB_ADMIN_PORT=8090" "used twice: 8090"; }
test_rejects_bad_rate()          { _bad "HB_RATE=lots" "50r/s"; }
test_rejects_bad_memory()        { _bad "HB_APP_MEMORY=2GB" "512m or 2g"; }
test_rejects_bad_onoff()         { _bad "HB_REDIS=maybe" "redis.enabled: must be true or false"; }
test_rejects_relative_paths()    { _bad "HB_ROOT=relative/dir" "absolute path"; }
test_rejects_spaces_in_paths()   { _bad "HB_ROOT='/tmp/with space'" "may not contain spaces"; }
test_rejects_hook_path_without_slash() { _bad "HB_HOOK_PATHS=webhook" "must start with /"; }
test_rejects_weird_chars_in_paths()    { _bad "HB_BLOCKED_PREFIXES='/a;b'" "may contain only"; }
test_rejects_bad_subnet()        { _bad "HB_SUBNET=10.0.0.0" "IPv4 CIDR"; }
test_rejects_min_above_max_cpus(){ _bad "HB_APP_CPUS_MIN=4" "resources.minCpus (4) is above resources.cpus (2)"; }
test_rejects_quote_in_csp()      { _bad "HB_CSP='default-src \"self\"'" "double quotes"; }
test_rejects_too_few_images()    { _bad "HB_IMAGE_KEEP=1" "at least 2"; }
test_rejects_fast_polling()      { _bad "HB_WATCH_INTERVAL=5" "every 30 seconds"; }
test_ci_gate_needs_check_name()  { _bad "HB_CI_GATE=required" "ci.required needs ci.check"; }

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

# --- The manifest itself -------------------------------------------------------------

_manifest_bad() {   # json expected-message
  write_manifest "$1"
  run "${HB}" config --check
  assert_rc 1 "manifest $1 should be refused"
  assert_contains "${OUT}" "$2"
}

test_manifest_sections_map_to_settings() {
  write_manifest '{
    "name": "shop", "domain": "api.shop.io",
    "app": {"port": 8000, "readOnly": false},
    "resources": {"cpus": 1.5},
    "gateway": {"methods": ["GET", "POST"], "webhooks": {"paths": ["/a", "/b"]}},
    "ci": {"required": true, "check": "Deploy gate"},
    "incidents": {"github": true, "labels": ["incident", "p1"]}
  }'
  run "${HB}" config
  assert_rc 0
  assert_contains "${OUT}" "HB_APP_PORT=8000"
  assert_contains "${OUT}" "HB_APP_READ_ONLY=off"
  assert_contains "${OUT}" "HB_APP_CPUS=1.5"
  assert_contains "${OUT}" "HB_ALLOWED_METHODS=GET POST"
  assert_contains "${OUT}" "HB_HOOK_PATHS=/a /b"
  assert_contains "${OUT}" "HB_CI_GATE=required"
  assert_contains "${OUT}" "HB_CI_CHECK_NAME=Deploy gate"
  assert_contains "${OUT}" "HB_INCIDENTS=github"
  assert_contains "${OUT}" "HB_INCIDENT_LABELS=incident,p1"
}

test_values_with_shell_characters_are_literal() {
  write_manifest '{"name": "shop", "domain": "api.shop.io",
    "deploy": {"smoke": "curl -fsS \"$HB_SMOKE_URL/\" && echo it'"'"'s `fine` $(no)"}}'
  run "${HB}" config --get deploy.smoke
  assert_eq 'curl -fsS "$HB_SMOKE_URL/" && echo it'"'"'s `fine` $(no)' "${OUT}"
}

test_get_takes_a_manifest_path() {
  write_config "HB_APP_PORT=8123"
  run "${HB}" config --get app.port
  assert_eq "8123" "${OUT}"
  run "${HB}" config --get app.nope
  assert_rc 1
}

test_json_syntax_errors_say_where() {
  _manifest_bad '{"name": "a",
  "domain": "b.example.com",
}' "line 3, column 1: trailing comma before }"
}

test_json_comments_are_refused() {
  _manifest_bad '{"name": "a" // the app
}' "comments are not allowed"
}

test_duplicate_keys_are_refused() {
  _manifest_bad '{"name": "a", "domain": "b.example.com", "name": "c"}' '"name" appears twice'
}

test_unknown_keys_suggest_the_right_one() {
  _manifest_bad '{"name": "a", "domain": "b.example.com", "app": {"prot": 3000}}' 'app.prot: not a setting (did you mean "app.port"?)'
}

test_types_are_checked() {
  _manifest_bad '{"name": "a", "domain": "b.example.com", "app": {"port": "3000"}}' "app.port: must be a whole number, not a string"
}

test_every_manifest_problem_is_listed_at_once() {
  write_manifest '{"name": "a", "domain": "b.example.com", "app": {"port": -1}, "redis": {"enabled": "yes"}, "gateway": {"methods": ["GET POST"]}}'
  run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "app.port: may not be negative"
  assert_contains "${OUT}" "redis.enabled: must be true or false"
  assert_contains "${OUT}" 'item 1 ("GET POST") may not contain spaces'
}

test_manifest_must_be_an_object() {
  _manifest_bad '["name"]' "must be a JSON object"
}

test_environment_overrides_keep_their_variable_names() {
  write_config
  HB_REDIS=maybe run "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "HB_REDIS='maybe'"
}

test_old_env_file_points_at_migrate() {
  printf 'HB_APP_NAME=demo\n' >"${WORK}/heisenberg.env"
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "hb config --migrate"
  run "${HB}" --config "${WORK}/heisenberg.env" config
  assert_rc 1
  assert_contains "${OUT}" "hb config --migrate"
}

test_env_policy_becomes_rules() {
  write_manifest '{"name": "a", "domain": "b.example.com", "envPolicy": {
    "require": ["NODE_ENV"], "forbid": {"NODE_ENV": ["development", "test"]},
    "forbidMatch": {"DATABASE_URL": "(localhost|127\\.0\\.0\\.1)"}, "minLength": {"SECRET": 32}}}'
  run "${HB}" config --get HB_POLICY_RULES
  assert_rc 0
  assert_eq "require NODE_ENV
forbid NODE_ENV development
forbid NODE_ENV test
forbid-match DATABASE_URL (localhost|127\.0\.0\.1)
min-length SECRET 32" "${OUT}"
}

test_env_policy_problems_are_reported() {
  _manifest_bad '{"name": "a", "domain": "b.example.com", "envPolicy": {"requir": ["X"]}}' 'unknown rule "requir" (did you mean "require"?)'
  _manifest_bad '{"name": "a", "domain": "b.example.com", "envPolicy": {"minLength": {"bad-name": 3}}}' '"bad-name" is not a variable name'
  _manifest_bad '{"name": "a", "domain": "b.example.com", "envPolicy": {"forbidMatch": {"X": ""}}}' "an empty pattern matches everything"
}

# --- The schema and the defaults --------------------------------------------------

_schema_keys() {   # "HB_NAME path" lines
  /usr/bin/osascript -l JavaScript "${HB_HOME}/lib/manifest.js" keys "$(cat "${HB_HOME}/schema/heisenberg.schema.json")" | tail -n +2
}

test_every_setting_has_exactly_one_manifest_key() {
  local in_schema in_defaults
  in_schema="$(_schema_keys | cut -d' ' -f1 | sort)"
  in_defaults="$(grep -oE '^HB_[A-Z0-9_]+' "${HB_HOME}/lib/defaults.env" | sort)"
  assert_eq "${in_defaults}" "${in_schema}" "schema and defaults.env must name the same settings"
  assert_eq "" "$(_schema_keys | cut -d' ' -f2 | sort | uniq -d)" "manifest paths used twice"
}

test_schema_defaults_match_defaults_env() {
  write_manifest '{"name": "demo", "domain": "api.example.com"}'
  local expected actual line
  expected="$(/usr/bin/osascript -l JavaScript "${HB_HOME}/lib/manifest.js" defaults "$(cat "${HB_HOME}/schema/heisenberg.schema.json")" | tail -n +2 | sort)"
  run "${HB}" config
  actual="$(grep '^HB_' <<<"${OUT}" | sort)"
  while IFS= read -r line; do
    grep -qxF -- "${line}" <<<"${actual}" || _hb_t_fail "schema default not in effect: ${line}"
  done <<<"${expected}"
}

test_schema_is_valid_json_with_descriptions() {
  run /usr/bin/osascript -l JavaScript -e "function run(a) {
    const s = JSON.parse(a[0]); const missing = [];
    (function walk(n, p) {
      if (!n.description && p) missing.push(p);
      if (n.properties) for (const k in n.properties) walk(n.properties[k], p ? p + '.' + k : k);
    })(s, '');
    return missing.join(' ');
  }" "$(cat "${HB_HOME}/schema/heisenberg.schema.json")"
  assert_rc 0
  assert_eq "" "${OUT}" "schema entries without a description"
}

test_templates_and_example_are_valid_manifests() {
  cp "${HB_HOME}/examples/hello-node/heisenberg.json" "${WORK}/heisenberg.json"
  run "${HB}" config --check
  assert_rc 0 "examples/hello-node/heisenberg.json"
}

# --- hb config --migrate ----------------------------------------------------------

test_migrate_converts_an_old_env_file() {
  cat >"${WORK}/heisenberg.env" <<'OLD'
# an old config
HB_APP_NAME=shop
HB_SERVER_NAME=api.shop.io
HB_GIT_URL='https://github.com/acme/shop.git'
HB_APP_PORT=8000
HB_APP_CPUS=1.5
HB_REDIS=on
HB_CI_GATE=required
HB_CI_CHECK_NAME="Deploy gate"
HB_HOOK_PATHS="/hooks/a /hooks/b"
HB_SMOKE_CMD='curl -fsS -H "Host: $HB_SMOKE_HOST" "$HB_SMOKE_URL/"'
HB_NOT_A_SETTING=1
OLD
  mkdir -p "${HOME}/.heisenberg/shop"
  printf 'require NODE_ENV\nforbid NODE_ENV development\nmin-length SECRET 32\n' >"${HOME}/.heisenberg/shop/policy.env"
  run "${HB}" config --migrate
  assert_rc 0
  assert_contains "${OUT}" "configuration is valid"
  assert_contains "${OUT}" "HB_NOT_A_SETTING"
  run "${HB}" config
  assert_contains "${OUT}" "HB_APP_PORT=8000"
  assert_contains "${OUT}" "HB_APP_CPUS=1.5"
  assert_contains "${OUT}" "HB_REDIS=on"
  assert_contains "${OUT}" "HB_CI_GATE=required"
  assert_contains "${OUT}" "HB_HOOK_PATHS=/hooks/a /hooks/b"
  assert_contains "${OUT}" 'HB_SMOKE_CMD=curl -fsS -H "Host: $HB_SMOKE_HOST" "$HB_SMOKE_URL/"'
  assert_contains "$(cat "${WORK}/heisenberg.json")" '"required": true'
  assert_contains "$(cat "${WORK}/heisenberg.json")" '"paths": ['
  run "${HB}" config --get HB_POLICY_RULES
  assert_eq "require NODE_ENV
forbid NODE_ENV development
min-length SECRET 32" "${OUT}"
}

test_migrate_ignores_the_environment() {
  printf 'HB_APP_NAME=shop\nHB_SERVER_NAME=api.shop.io\n' >"${WORK}/heisenberg.env"
  HB_SOAK_SECONDS=5 run "${HB}" config --migrate
  assert_rc 0
  assert_not_contains "$(cat "${WORK}/heisenberg.json")" "soakSeconds"
}

test_migrate_never_overwrites_without_force() {
  printf 'HB_APP_NAME=shop\nHB_SERVER_NAME=api.shop.io\n' >"${WORK}/heisenberg.env"
  write_manifest '{"name": "keep", "domain": "keep.example.com"}'
  run "${HB}" config --migrate
  assert_rc 1
  assert_contains "${OUT}" "already exists"
  assert_contains "$(cat "${WORK}/heisenberg.json")" '"keep"'
  run "${HB}" config --migrate --force
  assert_rc 0
  assert_contains "$(cat "${WORK}/heisenberg.json")" '"shop"'
}

test_environment_values_may_span_lines() {
  write_config
  HB_SMOKE_CMD="echo one
echo two" run "${HB}" config --get deploy.smoke
  assert_rc 0
  assert_eq "echo one
echo two" "${OUT}"
}
