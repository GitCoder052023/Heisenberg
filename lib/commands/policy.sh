# hb-command: policy
# hb-summary: Check the app's secrets file against its env policy
# hb-config:  required
# hb-usage:   hb policy
# hb-help:    Checks the secrets file (paths.envFile): permissions, KEY=value
# hb-help:    format, REDIS_PASSWORD when Redis is on, and every rule in envPolicy
# hb-help:    in heisenberg.json (see docs/manifest.md). Prints variable names,
# hb-help:    never values.

hb_use policy

cmd_policy() {
  [[ $# -eq 0 ]] || hb_fail "hb policy takes no options"
  if hb_policy_check; then
    if [[ -n "${HB_POLICY_RULES}" ]]; then
      echo "the app environment passes its policy ($(grep -c . <<<"${HB_POLICY_RULES}" | tr -d ' ') rules)"
    else
      echo "the app environment passes the built-in checks (no envPolicy in the manifest)"
    fi
  else
    echo "the app environment fails its policy:" >&2
    printf '  - %s\n' "${HB_POLICY_PROBLEMS[@]}" >&2
    return 1
  fi
}
