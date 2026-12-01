# The dispatcher: help, version, the alias, unknown input.

test_version_matches_file() {
  run "${HB}" --version
  assert_rc 0
  assert_eq "hb $(cat "${HB_HOME}/VERSION")" "${OUT}"
}

test_heisenberg_alias_runs_the_same_script() {
  run "${HB_HOME}/bin/heisenberg" version
  assert_rc 0
  assert_eq "hb $(cat "${HB_HOME}/VERSION")" "${OUT}"
}

test_alias_works_through_another_symlink() {
  ln -s "${HB_HOME}/bin/heisenberg" "${WORK}/linked-hb"
  run "${WORK}/linked-hb" version
  assert_rc 0
}

test_help_lists_every_command_file() {
  run "${HB}" help
  assert_rc 0
  local f name
  for f in "${HB_HOME}"/lib/commands/*.sh; do
    name="$(sed -n 's/^# hb-command:[[:space:]]*//p' "${f}")"
    assert_contains "${OUT}" "  ${name} " "help should list ${name}"
  done
}

test_every_command_has_a_complete_header() {
  local f key
  for f in "${HB_HOME}"/lib/commands/*.sh; do
    for key in command summary config usage; do
      grep -q "^# hb-${key}:" "${f}" || _hb_t_fail "$(basename "${f}") has no hb-${key} header"
    done
    grep -qE '^# hb-config:[[:space:]]*(required|optional|none)$' "${f}" || _hb_t_fail "$(basename "${f}"): bad hb-config"
    local name; name="$(sed -n 's/^# hb-command:[[:space:]]*//p' "${f}")"
    assert_eq "$(basename "${f}" .sh)" "${name}" "file name and command name must match"
    grep -q "^cmd_$(printf '%s' "${name}" | tr '-' '_')()" "${f}" || _hb_t_fail "$(basename "${f}") does not define cmd_${name}"
  done
}

test_command_help() {
  run "${HB}" help init
  assert_rc 0
  assert_contains "${OUT}" "Usage: hb init"
}

test_unknown_command_fails() {
  run "${HB}" frobnicate
  assert_rc 1
  assert_contains "${OUT}" "no such command: frobnicate"
}

test_command_names_cannot_escape_the_commands_dir() {
  run "${HB}" ../core
  assert_rc 1
  assert_contains "${OUT}" "no such command"
}

test_unknown_global_option_fails() {
  run "${HB}" --bogus version
  assert_rc 1
}

test_config_required_commands_explain_missing_file() {
  run "${HB}" doctor
  assert_rc 1
  assert_contains "${OUT}" "no heisenberg.json here"
}

test_no_color_means_no_escape_codes() {
  write_config
  run "${HB}" --no-color config --check
  assert_not_contains "${OUT}" $'\033'
}

test_no_shipped_file_is_gitignored() {
  # lib/defaults.env was once excluded by a '*.env' rule; a clone had no defaults.
  command -v git >/dev/null || return 0
  [[ -d "${HB_HOME}/.git" ]] || return 0
  local ignored
  ignored="$(cd "${HB_HOME}" && find bin lib stack templates host observability ci-runner examples -type f 2>/dev/null \
    | git check-ignore --stdin || true)"
  assert_eq "" "${ignored}" "these files are ignored by .gitignore and would not ship"
}

test_every_module_named_in_hb_use_exists() {
  local names n
  names="$(grep -rhoE '^[[:space:]]*hb_use [a-z ]+' "${HB_HOME}/lib" "${HB_HOME}/tests" | sed 's/^[[:space:]]*hb_use //' | tr ' ' '\n' | sort -u)"
  for n in ${names}; do
    assert_file "${HB_HOME}/lib/${n}.sh" "hb_use names a module that does not exist"
  done
}

test_every_module_is_used() {
  local f m
  for f in "${HB_HOME}"/lib/*.sh; do
    m="$(basename "${f}" .sh)"
    case "${m}" in core|config|cli) continue ;; esac   # loaded by bin/hb itself
    grep -rqE "hb_use .*\b${m}\b" "${HB_HOME}/lib" || _hb_t_fail "lib/${m}.sh is never loaded"
  done
}

test_modules_load_alone() {
  # Each module, with what it declares, loads cleanly into a fresh shell.
  write_config
  local f m
  for f in "${HB_HOME}"/lib/*.sh; do
    m="$(basename "${f}" .sh)"
    case "${m}" in core|config|cli) continue ;; esac
    run bash -c "set -euo pipefail; source '${HB_HOME}/lib/core.sh'; source '${HB_HOME}/lib/config.sh'; hb_load_config '${WORK}/heisenberg.json'; hb_use ${m}"
    assert_rc 0 "module ${m} does not load on its own"
  done
}

test_commands_do_not_source_libraries_directly() {
  local hits
  hits="$(grep -n '^[[:space:]]*source ' "${HB_HOME}"/lib/commands/*.sh || true)"
  assert_eq "" "${hits}" "commands must load modules with hb_use"
}
