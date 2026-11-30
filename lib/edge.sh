# The optional edge worker: telling it about planned downtime.
# shellcheck shell=bash
#
# The Worker lives at Cloudflare, in front of HB_SERVER_NAME (edge/worker.js).
# The Mac reaches it at https://HB_SERVER_NAME/__heisenberg/state with a bearer
# token kept in $HB_ROOT/edge.env (mode 600).

HB_EDGE_ENV="${HB_ROOT}/edge.env"

hb_edge_enabled() { [[ "${HB_EDGE}" == "on" ]]; }

hb_edge_token() { hb_env_get "${HB_EDGE_ENV}" HB_EDGE_TOKEN; }

# hb_edge_notify pause|resume [reason] -> 0 when told (or the edge is off).
hb_edge_notify() {
  hb_edge_enabled || return 0
  local action="$1" reason="${2:-}" token code
  token="$(hb_edge_token)" || { hb_warn "no edge token in ${HB_EDGE_ENV} (hb edge init)"; return 1; }
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
    -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
    --data "{\"action\":\"${action}\",\"reason\":\"${reason//\"/}\"}" \
    "https://${HB_SERVER_NAME}/__heisenberg/state" 2>/dev/null || echo 000)"
  if [[ "${code}" == 2* ]]; then
    hb_info "edge worker told: ${action}"
    return 0
  fi
  hb_warn "the edge worker answered ${code} to ${action}"
  return 1
}
