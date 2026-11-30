#!/bin/sh
# ==============================================================================
# Heisenberg env guard -- the app container's entrypoint
# ==============================================================================
# Refuses to start the app when its environment breaks the policy in
# /opt/heisenberg/guard/policy.env, then becomes the app (exec "$@").
#
# Why a second check inside the container when `hb deploy` already checks the
# env file on the host: the host check runs at deploy time, but containers are
# also started by Docker on its own (after a reboot, after a crash). This is
# the last gate before a misconfigured process is reachable from the internet.
#
# POSIX sh only: app images range from Alpine (busybox) to distroless-with-sh.
# Prints variable NAMES, never values.
#
# Policy lines (same format the host check reads):
#   require       KEY          KEY must be set and non-empty
#   forbid        KEY VALUE    KEY must not equal VALUE
#   require-match KEY ERE      KEY must match the extended regex
#   forbid-match  KEY ERE      KEY must not match the extended regex
#   min-length    KEY N        KEY must be at least N characters
# ==============================================================================
set -eu

POLICY="${HB_GUARD_POLICY:-/opt/heisenberg/guard/policy.env}"
problems=0

complain() {
  echo "heisenberg-guard: $*" >&2
  problems=$((problems + 1))
}

value_of() {
  # Indirect lookup without bash's ${!name}.
  eval "printf '%s' \"\${$1:-}\""
}

# Parsed with `read`, never `set --`: the positional parameters are the app's
# own command, which must reach the exec below untouched. IFS is a space and
# a literal tab character.
if [ -f "${POLICY}" ]; then
  while IFS=' 	' read -r rule key arg || [ -n "${rule:-}" ]; do
    case "${rule:-}" in ''|'#'*) continue ;; esac
    case "${key:-}" in
      ''|*[!A-Za-z0-9_]*|[0-9]*) complain "policy has a bad variable name in a '${rule}' rule"; continue ;;
    esac
    value="$(value_of "${key}")"
    case "${rule}" in
      require)
        [ -n "${value}" ] || complain "${key} is required but empty or unset" ;;
      forbid)
        [ "${value}" != "${arg:-}" ] || complain "${key} has a forbidden value" ;;
      require-match)
        printf '%s' "${value}" | grep -Eq -- "${arg:-}" || complain "${key} does not match the required pattern" ;;
      forbid-match)
        if printf '%s' "${value}" | grep -Eq -- "${arg:-}"; then complain "${key} matches a forbidden pattern"; fi ;;
      min-length)
        case "${arg:-}" in ''|*[!0-9]*) complain "min-length for ${key} needs a number"; continue ;; esac
        [ "${#value}" -ge "${arg}" ] || complain "${key} is shorter than ${arg} characters" ;;
      *)
        complain "unknown policy rule '${rule}'" ;;
    esac
    rule=""; key=""; arg=""
  done <"${POLICY}"
fi

if [ "${problems}" -gt 0 ]; then
  echo "heisenberg-guard: refusing to start: ${problems} policy problem(s)" >&2
  exit 78   # EX_CONFIG
fi

[ "$#" -gt 0 ] || { echo "heisenberg-guard: no command to run (set HB_APP_COMMAND)" >&2; exit 64; }
exec "$@"
