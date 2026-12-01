# hb-command: config
# hb-summary: Show, check or migrate the configuration
# hb-config:  optional
# hb-usage:   hb config [--check | --get KEY | --json | --migrate [FILE] [--force]]
# hb-help:    Without options, prints every HB_* setting after the environment,
# hb-help:    heisenberg.json and the defaults are combined.
# hb-help:
# hb-help:      --check     validate, list every problem, exit 1 if there are any
# hb-help:      --get KEY   print one value (for scripts); KEY is a manifest
# hb-help:                  path such as app.port, or a name such as HB_APP_PORT
# hb-help:      --json      every setting as one JSON object (for tools)
# hb-help:      --migrate   convert a heisenberg.env from Heisenberg 0.1 (default
# hb-help:                  ./heisenberg.env) to heisenberg.json beside it, folding
# hb-help:                  in its policy.env as envPolicy. --force replaces an
# hb-help:                  existing heisenberg.json. The old files are left alone.

cmd_config() {
  case "${1:-}" in
    --check)
      if hb_validate_config; then
        echo "configuration is valid${HB_CONFIG_FILE:+ (${HB_CONFIG_FILE})}"
      else
        echo "configuration is not valid${HB_CONFIG_FILE:+ (${HB_CONFIG_FILE})}:" >&2
        printf '%s\n' "${HB_CONFIG_ERRORS[@]}" | hb_config_label | sed 's/^/  - /' >&2
        return 1
      fi
      ;;
    --get)
      [[ -n "${2:-}" ]] || hb_fail "--get needs a setting, such as app.port or HB_APP_PORT"
      local name="$2"
      if [[ "${name}" != HB_* ]]; then
        name="$(hb_config_env_of "$2")" || hb_fail "unknown setting: $2"
      fi
      hb_config_keys | grep -qx "${name}" || hb_fail "unknown setting: $2"
      printf '%s\n' "${!name-}"
      ;;
    --json)
      hb_print_config_json
      ;;
    --migrate)
      shift
      hb_use migrate
      hb_config_migrate "$@"
      ;;
    "")
      [[ -n "${HB_CONFIG_FILE}" ]] && echo "# from ${HB_CONFIG_FILE}" || echo "# no heisenberg.json found; defaults only"
      hb_print_config
      ;;
    *) hb_fail "unknown option: $1 (see: hb help config)" ;;
  esac
}
