# The production checkout of the app's repository ($HB_REPO).
# shellcheck shell=bash

hb_ensure_checkout() {
  if [[ -d "${HB_REPO}/.git" ]]; then return 0; fi
  [[ -n "${HB_GIT_URL}" ]] || hb_fail "HB_GIT_URL is not set; there is nothing to deploy from"
  hb_info "cloning ${HB_GIT_URL} into ${HB_REPO}"
  mkdir -p "$(dirname "${HB_REPO}")"
  "${HB_GIT_BIN}" clone --quiet "${HB_GIT_URL}" "${HB_REPO}" 2>&1 | hb_indent
  [[ -d "${HB_REPO}/.git" ]] || hb_fail "could not clone ${HB_GIT_URL}"
}

# Prints the full sha a ref resolves to (remote branch first), or fails.
hb_resolve_ref() {
  local ref="$1" candidate sha
  for candidate in "origin/${ref}" "${ref}"; do
    if sha="$("${HB_GIT_BIN}" -C "${HB_REPO}" rev-parse --verify --quiet "${candidate}^{commit}")"; then
      printf '%s' "${sha}"
      return 0
    fi
  done
  return 1
}
