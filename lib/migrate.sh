# hb config --migrate: heisenberg.env from Heisenberg 0.1 -> heisenberg.json.
# shellcheck shell=bash
#
# The old format was a shell file of HB_NAME=value lines that hb sourced, so it
# is read the same way here, once, and never again. The conversion itself
# (types, lists, the policy rules) is lib/manifest.js's from-env.

# hb_config_migrate [FILE] [--force]
hb_config_migrate() {
  local src="" force=0
  while (($#)); do
    case "$1" in
      --force) force=1 ;;
      -*) hb_fail "unknown option: $1 (see: hb help config)" ;;
      *) [[ -z "${src}" ]] || hb_fail "--migrate takes one file"; src="$1" ;;
    esac
    shift
  done
  src="${src:-${PWD}/heisenberg.env}"
  [[ -f "${src}" ]] || hb_fail "${src} not found"
  local dest
  dest="$(cd "$(dirname "${src}")" && pwd)/${HB_MANIFEST_NAME}"
  [[ ! -e "${dest}" || "${force}" == "1" ]] || hb_fail "${dest} already exists. Pass --force to replace it."

  # The old file was sourced, so read it the same way: in a subshell with no
  # HB_* variables of ours or the environment's, keeping only what it sets.
  # The last pair is where its env policy lived.
  local pairs=() item
  while IFS= read -r -d '' item; do
    pairs+=("${item}")
  done < <(
    for v in $(compgen -v HB_); do unset "${v}" 2>/dev/null || true; done
    # shellcheck disable=SC1090
    source "${src}" >/dev/null 2>&1 || exit 1
    for v in $(compgen -v HB_); do printf '%s\0%s\0' "${v}" "${!v}"; done
    printf '%s\0%s\0' HB_POLICY_FILE \
      "${HB_POLICY_FILE:-${HB_ROOT:-${HOME}/.heisenberg/${HB_APP_NAME:-unnamed}}/policy.env}"
  )
  ((${#pairs[@]} > 2)) || hb_fail "could not read ${src} (it must be a shell file of HB_NAME=value lines)"

  local policy_file="${pairs[${#pairs[@]} - 1]}" policy_text=""
  [[ -f "${policy_file}" ]] && policy_text="$(cat "${policy_file}")"

  local out skipped
  if ! out="$(hb_manifest from-env "${policy_text}" "${pairs[@]}")"; then
    {
      printf '\n%serror:%s could not convert %s\n' "${HB_RED}" "${HB_RESET}" "${policy_file}"
      printf '%s\n' "${out}" | sed 's/^/    - /'
    } >&2
    exit 1
  fi
  skipped="$(head -1 <<<"${out}" | sed 's/^#skipped *//')"
  local tmp="${dest}.tmp.$$"
  tail -n +2 <<<"${out}" >"${tmp}" && mv -f "${tmp}" "${dest}"
  hb_info "wrote ${dest}"
  [[ -z "${policy_text}" ]] || hb_info "folded ${policy_file} into it as envPolicy"
  [[ -z "${skipped}" ]] || hb_warn "not settings, so not carried over: ${skipped}"

  # Check the result with the real loader and rules, in a fresh process.
  if "${HB_HOME}/bin/hb" --config "${dest}" config --check; then
    hb_hint "Delete ${src}${policy_text:+ and ${policy_file}} once you are happy with it, and run hb agents install again so the watcher reads the new file."
  else
    hb_warn "fix the problems above in ${dest}"
    return 1
  fi
}
