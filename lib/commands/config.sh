# hb-command: config
# hb-summary: Show or check the resolved configuration
# hb-config:  optional
# hb-usage:   hb config [--check | --get KEY]
# hb-help:    Without options, prints every HB_* setting after the environment,
# hb-help:    heisenberg.env and the defaults are combined.
# hb-help:
# hb-help:      --check     validate, list every problem, exit 1 if there are any
# hb-help:      --get KEY   print one value (for scripts)

cmd_config() {
  case "${1:-}" in
    --check)
      if hb_validate_config; then
        echo "configuration is valid${HB_CONFIG_FILE:+ (${HB_CONFIG_FILE})}"
      else
        echo "configuration is not valid${HB_CONFIG_FILE:+ (${HB_CONFIG_FILE})}:" >&2
        printf '  - %s\n' "${HB_CONFIG_ERRORS[@]}" >&2
        return 1
      fi
      ;;
    --get)
      [[ -n "${2:-}" ]] || hb_fail "--get needs a setting name"
      hb_config_keys | grep -qx "$2" || hb_fail "unknown setting: $2"
      printf '%s\n' "${!2-}"
      ;;
    "")
      [[ -n "${HB_CONFIG_FILE}" ]] && echo "# from ${HB_CONFIG_FILE}" || echo "# no heisenberg.env found; defaults only"
      hb_print_config
      ;;
    *) hb_fail "unknown option: $1 (see: hb help config)" ;;
  esac
}
