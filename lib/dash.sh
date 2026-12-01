# The deployments dashboard (hb dash): its token and what it needs to start.
# shellcheck shell=bash
#
# The server itself is TypeScript (dashboard/server), run by Node with no
# install step; the UI is built into dashboard/dist and committed.

HB_DASH_TOKEN_FILE="${HB_ROOT}/dash.env"
HB_DASH_HOST="hb.localhost"

hb_dash_url() { printf 'http://%s:%s' "${HB_DASH_HOST}" "${HB_DASH_PORT}"; }

# The token, created on first use: 32 random bytes, in a file only you can read,
# outside any repository.
hb_dash_ensure_token() {
  [[ -f "${HB_DASH_TOKEN_FILE}" ]] && return 0
  hb_require_bin openssl
  mkdir -p "${HB_ROOT}" && chmod 700 "${HB_ROOT}"
  ( umask 077; printf 'HB_DASH_TOKEN=%s\n' "$(openssl rand -hex 32)" >"${HB_DASH_TOKEN_FILE}" )
  hb_info "created the dashboard token in ${HB_DASH_TOKEN_FILE} (mode 600)"
}

hb_dash_token() { sed -n 's/^HB_DASH_TOKEN=//p' "${HB_DASH_TOKEN_FILE}" 2>/dev/null | head -1; }

# Everything the server checks at start, checked here first so the problem is
# reported by hb, in hb's words.
hb_dash_prepare() {
  hb_dash_ensure_token
  local mode; mode="$(hb_file_mode "${HB_DASH_TOKEN_FILE}")"
  [[ "${mode}" == "600" || "${mode}" == "400" ]] || hb_fail "${HB_DASH_TOKEN_FILE} is mode ${mode}; run: chmod 600 ${HB_DASH_TOKEN_FILE}"
  [[ -f "${HB_HOME}/dashboard/dist/index.html" ]] || \
    hb_fail "the dashboard UI is not built in ${HB_HOME}/dashboard/dist (npm --prefix ${HB_HOME}/dashboard ci && npm --prefix ${HB_HOME}/dashboard run build)"
}

# Is a dashboard answering on this app's port? (0 = yes)
hb_dash_answering() {
  curl -fsS --max-time 2 -o /dev/null -H "Host: ${HB_DASH_HOST}:${HB_DASH_PORT}" \
    "http://127.0.0.1:${HB_DASH_PORT}/api/session" 2>/dev/null
}

# A one-time sign-in URL from the running server. The token goes to curl on
# stdin, never on its command line where ps would show it.
hb_dash_login_url() {
  local out
  out="$(printf '%s: %s\n' "x-hb-dash-token" "$(hb_dash_token)" | curl -fsS --max-time 5 -X POST \
    -H @- -H "Host: ${HB_DASH_HOST}:${HB_DASH_PORT}" -H 'content-type: application/json' --data '{}' \
    "http://127.0.0.1:${HB_DASH_PORT}/api/login-codes" 2>/dev/null)" || return 1
  sed -n 's/.*"url":"\([^"]*\)".*/\1/p' <<<"${out}"
}
