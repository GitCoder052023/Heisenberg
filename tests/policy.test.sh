# hb policy: the host-side check of the secrets file.

_env() {   # lines for app.env
  write_config "$@"
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; : >"${HOME}/.heisenberg/demo/app.env" )
}
_secrets() { printf '%s\n' "$@" >>"${HOME}/.heisenberg/demo/app.env"; }
# The manifest with this envPolicy object.
_rules() {
  write_manifest '{"name": "demo", "domain": "api.example.com", "envPolicy": '"$1"'}'
}

test_clean_env_passes() {
  _env; _secrets "NODE_ENV=production"
  run "${HB}" policy
  assert_rc 0
  assert_contains "${OUT}" "built-in checks"
}

test_missing_secrets_file() {
  write_config
  run "${HB}" policy
  assert_rc 1
  assert_contains "${OUT}" "does not exist"
}

test_loose_permissions() {
  _env; chmod 644 "${HOME}/.heisenberg/demo/app.env"
  run "${HB}" policy
  assert_rc 1
  assert_contains "${OUT}" "chmod 600"
}

test_export_lines_are_rejected() {
  _env; _secrets "export NODE_ENV=production"
  run "${HB}" policy
  assert_rc 1
  assert_contains "${OUT}" "'export' lines"
}

test_non_assignment_lines_are_rejected() {
  _env; _secrets "NODE_ENV=production" "this is not valid"
  run "${HB}" policy
  assert_rc 1
  assert_contains "${OUT}" "line 2 is not KEY=value"
}

test_rules_are_applied() {
  _env; _secrets "NODE_ENV=development" "DATABASE_URL=postgres://u:secretpw@localhost/x"
  _rules '{"require": ["NODE_ENV", "API_KEY"], "forbid": {"NODE_ENV": "development"},
    "forbidMatch": {"DATABASE_URL": "(localhost|127\\.0\\.0\\.1)"}, "minLength": {"NODE_ENV": 50}}'
  run "${HB}" policy
  assert_rc 1
  assert_contains "${OUT}" "NODE_ENV has a forbidden value"
  assert_contains "${OUT}" "DATABASE_URL matches a forbidden pattern"
  assert_contains "${OUT}" "API_KEY is required"
  assert_contains "${OUT}" "shorter than 50"
  assert_not_contains "${OUT}" "secretpw"
}

test_passing_rules() {
  _env; _secrets 'NODE_ENV="production"' "API_KEY=abc"
  _rules '{"require": ["NODE_ENV", "API_KEY"], "forbid": {"NODE_ENV": "development"}, "requireMatch": {"NODE_ENV": "^prod"}}'
  run "${HB}" policy
  assert_rc 0
  assert_contains "${OUT}" "passes"
}

test_redis_password_required_when_redis_on() {
  _env "HB_REDIS=on"; _secrets "REDIS_PASSWORD=short"
  run "${HB}" policy
  assert_rc 1
  assert_contains "${OUT}" "REDIS_PASSWORD"
}

test_host_and_container_read_the_same_rules() {
  # The rules hb renders for the in-container guard are the ones the host checks.
  _env; _secrets "NODE_ENV=production" "DATABASE_URL=postgres://db.example.com/x" "SESSION_SECRET=$(printf 'x%.0s' {1..40})"
  _rules '{"require": ["NODE_ENV", "DATABASE_URL"], "forbid": {"NODE_ENV": ["development", "test"]},
    "requireMatch": {"DATABASE_URL": "^postgres://"}, "forbidMatch": {"DATABASE_URL": "(localhost|127\\.0\\.0\\.1)"},
    "minLength": {"SESSION_SECRET": 32}}'
  run "${HB}" policy
  assert_rc 0
  assert_contains "${OUT}" "passes its policy (7 rules)"
  run "${HB}" config --get HB_POLICY_RULES
  printf '%s\n' "${OUT}" >"${WORK}/rendered-policy"
  HB_GUARD_POLICY="${WORK}/rendered-policy" NODE_ENV=production \
    DATABASE_URL=postgres://db.example.com/x SESSION_SECRET="$(printf 'x%.0s' {1..40})" \
    run /bin/sh "${HB_HOME}/stack/guard/hb-guard.sh" true
  assert_rc 0
  HB_GUARD_POLICY="${WORK}/rendered-policy" NODE_ENV=test \
    DATABASE_URL=postgres://localhost/x SESSION_SECRET=short \
    run /bin/sh "${HB_HOME}/stack/guard/hb-guard.sh" true
  assert_rc 78
  assert_contains "${OUT}" "3 policy problem(s)"
}

test_example_policy_passes_a_production_env() {
  cp "${HB_HOME}/examples/hello-node/heisenberg.json" "${WORK}/heisenberg.json"
  mkdir -p "${HOME}/.heisenberg/hello-node"
  ( umask 077; echo "NODE_ENV=production" >"${HOME}/.heisenberg/hello-node/app.env" )
  run "${HB}" policy
  assert_rc 0
}
