# The command dispatcher.
# shellcheck shell=bash disable=SC2034
# SC2034 is off for this file: --no-color clears the colour codes, and --config sets HB_CONFIG, for the other modules.
#
# Each command is one file, lib/commands/<name>.sh, that defines cmd_<name>
# (dashes become underscores) and starts with a header the dispatcher reads:
#
#   # hb-command: doctor
#   # hb-summary: Check this Mac is ready to host the backend
#   # hb-config:  required | optional | none
#   # hb-usage:   hb doctor [--strict]
#   # hb-help:    Any number of lines of help text.
#
# Adding a command is adding a file; nothing here changes.

HB_COMMANDS_DIR="${HB_HOME}/lib/commands"

_hb_header() {   # file key -> value of the first "# hb-<key>:" line
  sed -n "s/^# hb-$2:[[:space:]]*//p" "$1" | head -1
}

_hb_command_file() {
  local name="$1"
  [[ "${name}" =~ ^[a-z][a-z0-9-]*$ ]] || return 1
  [[ -f "${HB_COMMANDS_DIR}/${name}.sh" ]] || return 1
  printf '%s' "${HB_COMMANDS_DIR}/${name}.sh"
}

hb_usage() {
  local f name
  cat <<EOF
${HB_BOLD}hb${HB_RESET} ${HB_VERSION} -- Heisenberg: self-host your backend on your own Mac

Usage: hb [--config FILE] <command> [options]

Commands:
EOF
  for f in "${HB_COMMANDS_DIR}"/*.sh; do
    name="$(_hb_header "${f}" command)"
    [[ -n "${name}" ]] || continue
    printf '  %-12s %s\n' "${name}" "$(_hb_header "${f}" summary)"
  done
  cat <<EOF

Global options:
  --config FILE   use this heisenberg.env (default: \$HB_CONFIG, then ./heisenberg.env)
  --no-color      plain output
  -h, --help      this help;  hb help <command> for one command
  --version       print the version
EOF
}

hb_command_help() {
  local f
  f="$(_hb_command_file "$1")" || hb_fail "no such command: $1 (see: hb help)"
  printf '%s\n\n' "$(_hb_header "${f}" summary)"
  printf 'Usage: %s\n' "$(_hb_header "${f}" usage)"
  if grep -q '^# hb-help:' "${f}"; then
    echo
    sed -n 's/^# hb-help:[[:space:]]\{0,1\}//p' "${f}"
  fi
}

hb_main() {
  local config=""
  while (($#)); do
    case "$1" in
      --config)    [[ $# -ge 2 ]] || hb_fail "--config needs a file"; config="$2"; shift 2 ;;
      --config=*)  config="${1#--config=}"; shift ;;
      --no-color)  HB_BOLD=""; HB_RED=""; HB_GREEN=""; HB_YELLOW=""; HB_DIM=""; HB_RESET=""; shift ;;
      -h|--help)   hb_usage; return 0 ;;
      --version)   echo "hb ${HB_VERSION}"; return 0 ;;
      -*)          hb_fail "unknown option: $1 (see: hb help)" ;;
      *)           break ;;
    esac
  done

  local cmd="${1:-help}"
  (($#)) && shift

  if [[ "${cmd}" == "help" ]]; then
    if (($#)); then hb_command_help "$1"; else hb_usage; fi
    return 0
  fi

  local file
  file="$(_hb_command_file "${cmd}")" || hb_fail "no such command: ${cmd} (see: hb help)"

  local needs
  needs="$(_hb_header "${file}" config)"
  [[ -n "${config}" ]] && HB_CONFIG="${config}"
  case "${needs}" in
    none) ;;
    optional)
      hb_load_config "$(hb_find_config || true)"
      ;;
    *)
      local found
      found="$(hb_find_config)" || hb_fail "no heisenberg.env here. Run 'hb init' to create one, or pass --config FILE."
      hb_load_config "${found}"
      hb_require_valid_config
      ;;
  esac

  # shellcheck disable=SC1090
  source "${file}"
  "cmd_$(printf '%s' "${cmd}" | tr '-' '_')" "$@"
}
