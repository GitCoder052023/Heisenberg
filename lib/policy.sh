# The env policy, checked on the host against the secrets file.
# shellcheck shell=bash
#
# Same rule format as stack/guard/hb-guard.sh, which enforces it again inside
# the container. Reports variable NAMES only, never values.

HB_POLICY_PROBLEMS=()

_hb_policy_bad() { HB_POLICY_PROBLEMS+=("$*"); }

# hb_policy_check -> 0 when the env file passes; problems in HB_POLICY_PROBLEMS.
hb_policy_check() {
  HB_POLICY_PROBLEMS=()
  local env="${HB_ENV_FILE}" policy="${HB_POLICY_FILE}"

  if [[ ! -f "${env}" ]]; then
    _hb_policy_bad "the secrets file ${env} does not exist (hb init creates it)"
    return 1
  fi
  local mode; mode="$(hb_file_mode "${env}")"
  [[ "${mode}" == "600" || "${mode}" == "400" ]] || \
    _hb_policy_bad "${env} is mode ${mode}; it must be readable by you alone (chmod 600)"
  if grep -qE '^[[:space:]]*export[[:space:]]' "${env}"; then
    _hb_policy_bad "${env} has 'export' lines; Docker reads the file literally, so write KEY=value"
  fi
  local bad_line
  bad_line="$(grep -nvE '^[[:space:]]*(#|$)|^[A-Za-z_][A-Za-z0-9_]*=' "${env}" | head -1 | cut -d: -f1 || true)"
  [[ -z "${bad_line}" ]] || _hb_policy_bad "${env} line ${bad_line} is not KEY=value"

  if hb_is_on "${HB_REDIS}"; then
    local pw; pw="$(hb_env_get "${env}" REDIS_PASSWORD || true)"
    [[ "${pw}" =~ ^[A-Fa-f0-9]{32,}$ ]] || \
      _hb_policy_bad "HB_REDIS=on needs REDIS_PASSWORD of 32+ hex characters (openssl rand -hex 32)"
  fi

  if [[ -f "${policy}" ]]; then
    local line rule key arg value n=0
    while IFS= read -r line || [[ -n "${line}" ]]; do
      n=$((n + 1))
      [[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
      read -r rule key arg <<<"${line}"
      if [[ ! "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        _hb_policy_bad "${policy} line ${n}: bad variable name '${key}'"
        continue
      fi
      value="$(hb_env_get "${env}" "${key}" || true)"
      case "${rule}" in
        require)       [[ -n "${value}" ]] || _hb_policy_bad "${key} is required but empty or unset" ;;
        forbid)        [[ "${value}" != "${arg}" ]] || _hb_policy_bad "${key} has a forbidden value" ;;
        require-match) printf '%s' "${value}" | grep -Eq -- "${arg}" || _hb_policy_bad "${key} does not match the required pattern" ;;
        forbid-match)  if printf '%s' "${value}" | grep -Eq -- "${arg}"; then _hb_policy_bad "${key} matches a forbidden pattern"; fi ;;
        min-length)
          if [[ ! "${arg}" =~ ^[0-9]+$ ]]; then _hb_policy_bad "${policy} line ${n}: min-length needs a number"
          elif ((${#value} < arg)); then _hb_policy_bad "${key} is shorter than ${arg} characters"; fi ;;
        *) _hb_policy_bad "${policy} line ${n}: unknown rule '${rule}'" ;;
      esac
    done <"${policy}"
  fi

  ((${#HB_POLICY_PROBLEMS[@]} == 0))
}

hb_require_policy() {
  if ! hb_policy_check; then
    {
      printf '\n%serror:%s the app environment fails its policy\n' "${HB_RED}" "${HB_RESET}"
      printf '    - %s\n' "${HB_POLICY_PROBLEMS[@]}"
    } >&2
    exit 1
  fi
}
