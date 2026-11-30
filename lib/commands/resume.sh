# hb-command: resume
# hb-summary: Bring the backend back after hb pause
# hb-config:  required
# hb-usage:   hb resume
# hb-help:    Starts the app stack if it was stopped, reloads the tunnel agent,
# hb-help:    waits for Cloudflare to see it, and clears the planned-downtime flag.

hb_use state host edge compose

cmd_resume() {
  [[ $# -eq 0 ]] || hb_fail "hb resume takes no options"
  hb_step "Resuming ${HB_APP_NAME}"
  if [[ -f "${HB_RENDERED}/compose.yml" && -n "$(hb_current_tag)" ]]; then
    hb_require_docker
    hb_compose up -d 2>&1 | hb_indent
    hb_info "app stack up ($(hb_current_tag) as app-$(hb_active_color))"
  fi
  if [[ -f "$(hb_agent_plist tunnel)" ]]; then
    hb_agent_load tunnel
    if hb_tunnel_wait 60; then
      hb_info "tunnel connected"
    else
      hb_warn "the tunnel has not connected yet; see ${HB_LOG_DIR}/tunnel.log"
    fi
  else
    hb_warn "no tunnel agent installed (hb agents install tunnel)"
  fi
  rm -f "${HB_STATE}/offline"
  hb_edge_notify resume "" || hb_warn "could not tell the edge worker"
  hb_info "${HB_SERVER_NAME} is back"
}
