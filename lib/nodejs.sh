# Node, for the parts of hb written in TypeScript: the dashboard (hb dash) and
# the MCP server (hb mcp). They run on Node's own TypeScript support, with no
# npm install and no build, which needs Node 22.18 or later.
# shellcheck shell=bash

HB_NODE_MIN="22.18.0"

# The node binary as an absolute path, or fail saying how to get one.
hb_require_node() {
  local bin version
  bin="$(command -v "${HB_NODE_BIN}" 2>/dev/null || true)"
  [[ -n "${bin}" ]] || hb_fail "node not found (${HB_NODE_BIN}). Install Node ${HB_NODE_MIN} or later: brew install node"
  version="$("${bin}" -p 'process.versions.node' 2>/dev/null || true)"
  hb_node_version_ok "${version}" || \
    hb_fail "node ${version:-?} at ${bin} is too old; hb dash and hb mcp need ${HB_NODE_MIN} or later (brew upgrade node)"
  printf '%s' "${bin}"
}

hb_node_version_ok() {   # version -> 0 when at least HB_NODE_MIN
  local IFS=. have want i
  read -r -a have <<<"$1"
  read -r -a want <<<"${HB_NODE_MIN}"
  [[ "${have[0]:-}" =~ ^[0-9]+$ ]] || return 1
  for i in 0 1 2; do
    ((${have[i]:-0} > ${want[i]})) && return 0
    ((${have[i]:-0} < ${want[i]})) && return 1
  done
  return 0
}
