# hb-command: tunnel
# hb-summary: Connect HB_SERVER_NAME to this machine through a Cloudflare Tunnel
# hb-config:  required
# hb-usage:   hb tunnel setup | status | run
# hb-help:    setup   create (or reuse) the tunnel tunnel.name, write its
# hb-help:            config, and point the domain's DNS at it. Needs a one-time
# hb-help:            `cloudflared tunnel login` first, which opens a browser to pick
# hb-help:            the domain. Then run `hb agents install` to keep it running.
# hb-help:    status  connections registered with Cloudflare right now
# hb-help:    run     run the tunnel in the foreground (debugging; the agent normally does it)
# hb-help:
# hb-help:    Nothing on this machine listens on a routable address: cloudflared dials
# hb-help:    out, and Cloudflare sends requests back down that connection.

hb_use host

cmd_tunnel() {
  case "${1:-}" in
    setup)  _tunnel_setup ;;
    status) _tunnel_status ;;
    run)    exec "$(hb_resolve_bin "${HB_CLOUDFLARED_BIN}")" --config "${HB_TUNNEL_CONFIG}" --no-autoupdate tunnel run ;;
    *)      hb_fail "usage: hb tunnel setup | status | run" ;;
  esac
}

_tunnel_status() {
  local n
  n="$(hb_tunnel_ready_connections)"
  if [[ -n "${n}" && "${n}" -gt 0 ]]; then
    echo "tunnel ${HB_TUNNEL_NAME}: ${n} connection(s) to Cloudflare"
  else
    echo "tunnel ${HB_TUNNEL_NAME}: not connected (is the agent running? hb agents status)" >&2
    return 1
  fi
}

_tunnel_setup() {
  local cf; cf="$(hb_resolve_bin "${HB_CLOUDFLARED_BIN}" "$(hb_install_hint cloudflared)")"

  hb_step "Preflight"
  if [[ ! -f "${HB_TUNNEL_DIR}/cert.pem" ]]; then
    hb_fail "$(hb_host_noun) is not signed in to Cloudflare yet. Run this yourself (it opens a browser):
        cloudflared tunnel login
    pick the zone ${HB_SERVER_NAME#*.} (or its parent), then run hb tunnel setup again."
  fi
  if ! curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:${HB_ADMIN_PORT}${HB_READY_PATH}" 2>/dev/null; then
    hb_warn "the app is not answering ready on 127.0.0.1:${HB_ADMIN_PORT} yet; the tunnel will publish whatever is there"
    hb_hint "run hb deploy first, so the first visitor finds a working backend"
  fi
  hb_info "cloudflared ${cf}"

  hb_step "Tunnel ${HB_TUNNEL_NAME}"
  local id
  id="$(hb_tunnel_id)"
  if [[ -n "${id}" ]]; then
    hb_info "reusing the existing tunnel"
  else
    "${cf}" tunnel create "${HB_TUNNEL_NAME}" 2>&1 | hb_indent
    id="$(hb_tunnel_id)"
  fi
  [[ -n "${id}" ]] || hb_fail "could not find the id of tunnel ${HB_TUNNEL_NAME}"
  local creds="${HB_TUNNEL_DIR}/${id}.json"
  [[ -f "${creds}" ]] || hb_fail "the tunnel's credentials are not on $(hb_host_noun) (${creds}). If it was created elsewhere, copy that file here, or delete the tunnel and run setup again."
  chmod 600 "${creds}"
  hb_info "id ${id}, credentials ${creds} (mode 600)"

  hb_step "Configuration"
  hb_render_template "${HB_HOME}/host/tunnel/config.yml.template" "${HB_TUNNEL_CONFIG}" \
    __APP_NAME__ "${HB_APP_NAME}" __TUNNEL_ID__ "${id}" __CREDENTIALS_FILE__ "${creds}" \
    __METRICS_ADDR__ "$(hb_tunnel_metrics_addr)" __METRICS_PORT__ "${HB_TUNNEL_METRICS_PORT}" __SERVER_NAME__ "${HB_SERVER_NAME}" \
    __GATEWAY_PORT__ "${HB_GATEWAY_PORT}"
  "${cf}" tunnel --config "${HB_TUNNEL_CONFIG}" ingress validate 2>&1 | hb_indent
  hb_info "${HB_TUNNEL_CONFIG}"

  hb_step "DNS"
  if "${cf}" tunnel route dns --overwrite-dns "${HB_TUNNEL_NAME}" "${HB_SERVER_NAME}" 2>&1 | hb_indent; then
    hb_info "${HB_SERVER_NAME} -> ${id}.cfargotunnel.com"
  else
    hb_warn "the DNS route reported a problem; check ${HB_SERVER_NAME} in the Cloudflare dashboard"
  fi

  hb_step "Next"
  hb_hint "hb agents install   -- keep the tunnel (and auto-deploy) running across reboots"
  hb_hint "hb verify           -- check the whole path from the internet to the app"
}
