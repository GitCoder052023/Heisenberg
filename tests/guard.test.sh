# The in-container env guard (POSIX sh), run with the host's /bin/sh.

GUARD="${HB_HOME}/stack/guard/hb-guard.sh"

_policy() { printf '%s\n' "$@" >"${WORK}/policy.env"; export HB_GUARD_POLICY="${WORK}/policy.env"; }

test_passes_and_execs_the_command() {
  _policy "require NODE_ENV" "forbid NODE_ENV development"
  NODE_ENV=production run /bin/sh "${GUARD}" echo started
  assert_rc 0
  assert_eq "started" "${OUT}"
}

test_missing_required_variable_refuses() {
  _policy "require DATABASE_URL"
  run /bin/sh "${GUARD}" echo started
  assert_rc 78
  assert_contains "${OUT}" "DATABASE_URL is required"
  assert_not_contains "${OUT}" "started"
}

test_forbidden_value_refuses_without_printing_it() {
  _policy "forbid NODE_ENV development"
  NODE_ENV=development run /bin/sh "${GUARD}" echo started
  assert_rc 78
  assert_contains "${OUT}" "NODE_ENV has a forbidden value"
}

test_forbid_match_never_prints_the_value() {
  _policy 'forbid-match DATABASE_URL (localhost|127\.0\.0\.1)'
  DATABASE_URL="postgres://user:hunter2@localhost/db" run /bin/sh "${GUARD}" true
  assert_rc 78
  assert_not_contains "${OUT}" "hunter2"
  assert_contains "${OUT}" "DATABASE_URL matches a forbidden pattern"
}

test_require_match() {
  _policy 'require-match STRIPE_KEY ^sk_live_'
  STRIPE_KEY=sk_test_1 run /bin/sh "${GUARD}" true
  assert_rc 78
  STRIPE_KEY=sk_live_1 run /bin/sh "${GUARD}" true
  assert_rc 0
}

test_min_length() {
  _policy "min-length SECRET 8"
  SECRET=short run /bin/sh "${GUARD}" true
  assert_rc 78
  SECRET=long-enough run /bin/sh "${GUARD}" true
  assert_rc 0
}

test_regex_with_glob_characters_is_not_expanded() {
  touch "${WORK}/aaa" "${WORK}/bbb"
  _policy 'forbid-match MODE ^.*debug.*$'
  MODE=quiet run /bin/sh "${GUARD}" true
  assert_rc 0
  MODE=xdebugx run /bin/sh "${GUARD}" true
  assert_rc 78
}

test_reports_every_problem() {
  _policy "require A" "require B"
  run /bin/sh "${GUARD}" true
  assert_contains "${OUT}" "A is required"
  assert_contains "${OUT}" "B is required"
  assert_contains "${OUT}" "2 policy problem(s)"
}

test_bad_rules_refuse() {
  _policy "frobnicate X" "require 1BAD"
  run /bin/sh "${GUARD}" true
  assert_rc 78
  assert_contains "${OUT}" "unknown policy rule"
  assert_contains "${OUT}" "bad variable name"
}

test_comments_and_blank_lines() {
  _policy "# comment" "" "   " "require HOME"
  run /bin/sh "${GUARD}" true
  assert_rc 0
}

test_no_policy_file_just_runs() {
  export HB_GUARD_POLICY="${WORK}/none.env"
  run /bin/sh "${GUARD}" echo ran
  assert_rc 0
  assert_eq "ran" "${OUT}"
}

test_no_command_is_an_error() {
  _policy ""
  run /bin/sh "${GUARD}"
  assert_rc 64
}

test_arguments_pass_through_intact() {
  _policy ""
  run /bin/sh "${GUARD}" printf '%s|' "a b" '$HOME' "*"
  assert_eq 'a b|$HOME|*|' "${OUT}"
}
