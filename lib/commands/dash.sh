# hb-command: dash
# hb-summary: The deployments dashboard: every release from push to live, and its buttons
# hb-config:  required
# hb-usage:   hb dash [start | login [--print] | status | token]
# hb-help:    A web dashboard on this machine only, at http://hb.localhost:<ports.dashboard>
# hb-help:    (8092 by default): each commit on the branch with its CI check and
# hb-help:    job logs (failing tests pulled to the top), every deploy's stages,
# hb-help:    production's state, the CI runners, and everything started from
# hb-help:    it or by an AI agent through hb mcp. Its buttons run hb commands
# hb-help:    (deploy, rollback, pause, runners...); none can skip the CI gate.
# hb-help:
# hb-help:      start         run it in the foreground (the default)
# hb-help:      login         open it in your browser, signed in (a one-time code);
# hb-help:                    on a server with no desktop, prints the link instead
# hb-help:      status        is it running?
# hb-help:      token         where the sign-in token is kept
# hb-help:
# hb-help:    To keep it running in the background: hb agents install dash.
# hb-help:    It needs Node 22.18 or later; nothing to npm install.

hb_use nodejs dash host

cmd_dash() {
  case "${1:-start}" in
    start)
      local node; node="$(hb_require_node)"
      hb_dash_prepare
      if hb_dash_answering; then
        hb_fail "a dashboard is already running at $(hb_dash_url) (the dash agent?). hb dash login opens it."
      fi
      hb_step "Dashboard for ${HB_APP_NAME}: $(hb_dash_url)"
      hb_hint "sign in from another terminal with: hb dash login   (Ctrl-C stops it; running deploys carry on)"
      exec "${node}" "${HB_HOME}/dashboard/server/main.ts" --config "${HB_CONFIG_FILE}"
      ;;
    login)
      hb_dash_answering || hb_fail "no dashboard is running at $(hb_dash_url). Start it: hb dash (or hb agents install dash)"
      local url; url="$(hb_dash_login_url)" || hb_fail "the dashboard refused to mint a sign-in code (is ${HB_DASH_TOKEN_FILE} the one it started with?)"
      [[ -n "${url}" ]] || hb_fail "the dashboard answered without a sign-in link"
      if [[ "${2:-}" == "--print" ]]; then
        echo "${url}"
      elif hb_open_url "${url}"; then
        hb_info "opened ${HB_DASH_HOST}:${HB_DASH_PORT} in your browser (the code works once, for two minutes)"
      else
        # No browser here (a server): the link works from any machine that
        # forwards this port, since hb.localhost always means the machine
        # the browser runs on.
        echo "${url}"
        {
          hb_hint "no desktop browser here; open the link above (it works once, for two minutes) on a machine that forwards the port:"
          hb_hint "  ssh -L ${HB_DASH_PORT}:127.0.0.1:${HB_DASH_PORT} $(id -un)@<this server>"
        } >&2
      fi
      ;;
    status)
      if hb_dash_answering; then echo "running at $(hb_dash_url)"; else echo "not running ($(hb_dash_url))"; return 1; fi
      ;;
    token)
      hb_dash_ensure_token
      echo "${HB_DASH_TOKEN_FILE}"
      ;;
    *) hb_fail "unknown subcommand: $1 (see: hb help dash)" ;;
  esac
}
