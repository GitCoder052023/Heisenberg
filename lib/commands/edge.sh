# hb-command: edge
# hb-summary: Set up the optional Cloudflare Worker (maintenance page, uptime check)
# hb-config:  required
# hb-usage:   hb edge init | render | status
# hb-help:    init     create the shared token the Mac uses to tell the Worker about
# hb-help:             planned downtime ($HB_ROOT/edge.env, mode 600)
# hb-help:    render   write a ready-to-deploy Worker project to $HB_ROOT/edge/ and
# hb-help:             print the wrangler commands to deploy it
# hb-help:    status   what the Worker currently believes (live or paused)
# hb-help:
# hb-help:    Deploying is yours to run (npx wrangler deploy): it publishes to your
# hb-help:    Cloudflare account. Then set edge.enabled to true so hb pause/resume notify it.

hb_use edge

cmd_edge() {
  case "${1:-}" in
    init)   _edge_init ;;
    render) _edge_render ;;
    status) curl -fsS --max-time 10 "https://${HB_SERVER_NAME}/__heisenberg/state" || hb_fail "the Worker did not answer (is it deployed on ${HB_SERVER_NAME}?)"; echo ;;
    *)      hb_fail "usage: hb edge init | render | status" ;;
  esac
}

_edge_init() {
  if [[ -f "${HB_EDGE_ENV}" ]]; then
    hb_info "keeping the existing token in ${HB_EDGE_ENV}"
    return 0
  fi
  hb_require_bin openssl
  mkdir -p "${HB_ROOT}"
  ( umask 077; printf 'HB_EDGE_TOKEN=%s\n' "$(openssl rand -hex 32)" >"${HB_EDGE_ENV}" )
  hb_info "wrote ${HB_EDGE_ENV} (mode 600)"
  hb_hint "give the Worker the same value: npx wrangler secret put HB_EDGE_TOKEN"
}

_edge_render() {
  [[ -n "${HB_EDGE_ZONE}" ]] || hb_fail "set edge.zone (the Cloudflare zone of ${HB_SERVER_NAME}) in heisenberg.json"
  local out="${HB_ROOT}/edge"
  mkdir -p "${out}"
  cp "${HB_HOME}/edge/worker.js" "${out}/worker.js"
  hb_render_template "${HB_HOME}/edge/wrangler.toml.template" "${out}/wrangler.toml" \
    __APP_NAME__ "${HB_APP_NAME}" __SERVER_NAME__ "${HB_SERVER_NAME}" __ZONE__ "${HB_EDGE_ZONE}" \
    __KV_ID__ "${HB_EDGE_KV_ID:-REPLACE_WITH_KV_ID}" __HEALTH_PATH__ "${HB_HEALTH_PATH}" \
    __CHECK_MINUTES__ "${HB_EDGE_CHECK_MINUTES}"
  hb_step "Worker project written to ${out}"
  hb_hint "cd ${out}"
  [[ -n "${HB_EDGE_KV_ID:-}" ]] || hb_hint "npx wrangler kv namespace create HB_KV    # put the id in edge.kvNamespace, then hb edge render again"
  hb_hint "npx wrangler secret put HB_EDGE_TOKEN      # the value from ${HB_EDGE_ENV}"
  hb_hint "npx wrangler secret put TELEGRAM_BOT_TOKEN # optional: uptime alerts"
  hb_hint "npx wrangler secret put TELEGRAM_CHAT_ID   # optional"
  hb_hint "npx wrangler deploy"
  hb_hint "then set edge.enabled to true in heisenberg.json"
}
