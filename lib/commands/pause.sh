# hb-command: pause
# hb-summary: Take the backend offline on purpose (planned downtime)
# hb-config:  required
# hb-usage:   hb pause [--stop-app]
# hb-help:    Stops the tunnel agent, so the public hostname stops reaching this
# hb-help:    machine, and tells the watcher not to deploy. The app keeps running
# hb-help:    locally unless --stop-app is given. If the edge worker is set up
# hb-help:    (hb edge), visitors get its maintenance answer and its uptime check
# hb-help:    knows the downtime is planned. Bring it back with: hb resume

hb_use state host edge compose

cmd_pause() {
  local stop_app=0
  case "${1:-}" in --stop-app) stop_app=1 ;; "") ;; *) hb_fail "unknown option: $1" ;; esac

  hb_step "Pausing ${HB_APP_NAME}"
  hb_edge_notify pause "planned downtime" || hb_warn "could not tell the edge worker; its uptime check may alert"
  mkdir -p "${HB_STATE}"
  date -u +"since %Y-%m-%dT%H:%M:%SZ" >"${HB_STATE}/offline"
  hb_agent_unload tunnel
  hb_info "tunnel stopped: ${HB_SERVER_NAME} no longer reaches $(hb_host_noun)"
  if ((stop_app)); then
    hb_compose_all stop 2>&1 | hb_indent || true
    hb_info "app stack stopped"
  fi
  hb_hint "hb resume brings it back"
}
