# hb policy: the host-side check of the secrets file.

_env() {   # lines for app.env
  write_config "$@"
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; : >"${HOME}/.heisenberg/demo/app.env" )
}
_secrets() { printf '%s\n' "$@" >>"${HOME}/.heisenberg/demo/app.env"; }
_rules()   { printf '%s\n' "$@" >"${HOME}/.heisenberg/demo/policy.env"; }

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
  _rules "require NODE_ENV" "forbid NODE_ENV development" 'forbid-match DATABASE_URL (localhost|127\.0\.0\.1)' "require API_KEY" "min-length NODE_ENV 50"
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
  _rules "require NODE_ENV" "forbid NODE_ENV development" "require API_KEY" "require-match NODE_ENV ^prod"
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

test_host_and_container_read_the_same_example() {
  # The shipped example must be valid for both checkers.
  _env; _secrets "NODE_ENV=production" "DATABASE_URL=postgres://db.example.com/x" "SESSION_SECRET=$(printf 'x%.0s' {1..40})"
  cp "${HB_HOME}/templates/policy.env.example" "${HOME}/.heisenberg/demo/policy.env"
  run "${HB}" policy
  assert_rc 0
  HB_GUARD_POLICY="${HOME}/.heisenberg/demo/policy.env" NODE_ENV=production \
    DATABASE_URL=postgres://db.example.com/x SESSION_SECRET="$(printf 'x%.0s' {1..40})" \
    run /bin/sh "${HB_HOME}/stack/guard/hb-guard.sh" true
  assert_rc 0
}
