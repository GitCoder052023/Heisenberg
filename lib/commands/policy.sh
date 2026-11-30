# hb-command: policy
# hb-summary: Check the app's secrets file against its env policy
# hb-config:  required
# hb-usage:   hb policy
# hb-help:    Checks HB_ENV_FILE: permissions, KEY=value format, REDIS_PASSWORD
# hb-help:    when Redis is on, and every rule in HB_POLICY_FILE (see
# hb-help:    templates/policy.env.example). Prints variable names, never values.

# shellcheck source=../policy.sh
source "${HB_HOME}/lib/policy.sh"

cmd_policy() {
  [[ $# -eq 0 ]] || hb_fail "hb policy takes no options"
  if hb_policy_check; then
    if [[ -f "${HB_POLICY_FILE}" ]]; then
      echo "the app environment passes ${HB_POLICY_FILE}"
    else
      echo "the app environment passes the built-in checks (no policy file at ${HB_POLICY_FILE})"
    fi
  else
    echo "the app environment fails its policy:" >&2
    printf '  - %s\n' "${HB_POLICY_PROBLEMS[@]}" >&2
    return 1
  fi
}
