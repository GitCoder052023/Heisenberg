# hb mcp (registration, serving on stdio) and hb skill (install, path).
# The MCP protocol itself is covered by tests/mcp-server.test.mjs.

_mcp_config() {
  write_config "HB_GATEWAY_PORT=18490" "HB_ADMIN_PORT=18491" "HB_DASH_PORT=18492"
}

_have_node() {
  local v
  v="$(node -p 'process.versions.node' 2>/dev/null)" || return 1
  bash -c "source '${HB_HOME}/lib/core.sh'; HB_NODE_BIN=node; source '${HB_HOME}/lib/nodejs.sh'; hb_node_version_ok '${v}'"
}

test_mcp_needs_a_manifest() {
  run "${HB}" mcp config
  assert_rc 1
  assert_contains "${OUT}" "no heisenberg.json here"
}

test_mcp_config_prints_claude_code_and_json_registration() {
  _mcp_config
  run "${HB}" --config "${WORK}/heisenberg.json" mcp config
  assert_rc 0
  local manifest; manifest="$(cd "${WORK}" && pwd)/heisenberg.json"
  assert_contains "${OUT}" "claude mcp add heisenberg -- ${HB_HOME}/bin/hb --config ${manifest} mcp"
  assert_contains "${OUT}" "\"command\": \"${HB_HOME}/bin/hb\""
  assert_contains "${OUT}" "\"args\": [\"--config\", \"${manifest}\", \"mcp\"]"
  assert_contains "${OUT}" '"PATH": "'
  # The JSON part parses, and points at absolute paths.
  local json
  json="$(sed -n '/^{/,/^}/p' <<<"${OUT}")"
  run node -e '
    const j = JSON.parse(process.argv[1]).mcpServers.heisenberg;
    if (!j.command.startsWith("/") || !j.args[1].startsWith("/")) process.exit(1);
    if (j.args.join(" ") !== `--config ${j.args[1]} mcp`) process.exit(2);
    console.log("ok");' "${json}"
  assert_rc 0
  assert_eq "ok" "${OUT}"
}

test_mcp_config_name_option() {
  _mcp_config
  run "${HB}" mcp config --name shop-api
  assert_rc 0
  assert_contains "${OUT}" "claude mcp add shop-api -- "
  assert_contains "${OUT}" '"shop-api": {'
  run "${HB}" mcp config --name 'bad name'
  assert_rc 1
  assert_contains "${OUT}" "letters, digits"
  run "${HB}" mcp config --name
  assert_rc 1
  run "${HB}" mcp config --bogus
  assert_rc 1
  assert_contains "${OUT}" "unknown option: --bogus"
}

test_mcp_config_quotes_paths_with_spaces() {
  mkdir -p "${WORK}/my app"
  _mcp_config
  mv "${WORK}/heisenberg.json" "${WORK}/my app/heisenberg.json"
  run "${HB}" --config "${WORK}/my app/heisenberg.json" mcp config
  assert_rc 0
  assert_contains "${OUT}" "--config $(cd "${WORK}" && pwd)/my\\ app/heisenberg.json mcp"
  assert_contains "${OUT}" "\"$(cd "${WORK}" && pwd)/my app/heisenberg.json\""
}

test_mcp_unknown_subcommand() {
  _mcp_config
  run "${HB}" mcp frobnicate
  assert_rc 1
  assert_contains "${OUT}" "unknown subcommand: frobnicate"
  run "${HB}" mcp serve --extra
  assert_rc 1
}

test_mcp_fails_clearly_without_node() {
  _mcp_config
  run env HB_NODE_BIN=/nonexistent/node "${HB}" mcp
  assert_rc 1
  assert_contains "${OUT}" "node not found"
  stub_node_reporting 20.1.0 old-node
  run env HB_NODE_BIN=old-node "${HB}" mcp check
  assert_rc 1
  assert_contains "${OUT}" "too old"
}

test_mcp_serve_speaks_only_json_rpc_on_stdout() {
  _have_node || { echo "node >= 22.18 not available; skipped"; return 0; }
  _mcp_config
  local out err
  out="$(printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hb_config","arguments":{}}}' \
    | "${HB}" mcp 2>"${WORK}/stderr")"
  err="$(cat "${WORK}/stderr")"
  assert_eq 3 "$(printf '%s\n' "${out}" | wc -l | tr -d ' ')" "three requests, three replies"
  run node -e '
    const lines = process.argv[1].split("\n");
    for (const l of lines) { const m = JSON.parse(l); if (m.jsonrpc !== "2.0" || !m.result) process.exit(1); }
    const call = JSON.parse(lines[2]).result;
    if (call.isError || call.structuredContent.app !== "demo") process.exit(2);
    console.log(JSON.parse(lines[1]).result.tools.length);' "${out}"
  assert_rc 0
  assert_eq 23 "${OUT}"
  assert_contains "${err}" "MCP server on stdio"
}

test_mcp_check_round_trip() {
  _have_node || { echo "node >= 22.18 not available; skipped"; return 0; }
  _mcp_config
  run "${HB}" mcp check
  assert_rc 0
  assert_contains "${OUT}" "initialize: heisenberg $(cat "${HB_HOME}/VERSION")"
  assert_contains "${OUT}" "tools/list: 23 tools"
  assert_contains "${OUT}" "hb_config: demo"
}

test_skill_path() {
  run "${HB}" skill path
  assert_rc 0
  assert_eq "${HB_HOME}/skills/heisenberg" "${OUT}"
  assert_file "${OUT}/SKILL.md"
}

test_skill_has_valid_frontmatter() {
  local f="${HB_HOME}/skills/heisenberg/SKILL.md"
  assert_eq "---" "$(sed -n 1p "${f}")"
  assert_eq "name: heisenberg" "$(sed -n 2p "${f}")"
  assert_match "$(sed -n 3p "${f}")" '^description: .{40,}'
  assert_eq "---" "$(sed -n 4p "${f}")"
  local n; n="$(wc -l <"${f}" | tr -d ' ')"
  ((n <= 260)) || _hb_t_fail "SKILL.md has ${n} lines; keep it under ~250 and move detail to references/"
  # Every reference the skill names exists.
  local ref
  for ref in $(grep -oE 'references/[a-z-]+\.md' "${f}" | sort -u); do
    assert_file "${HB_HOME}/skills/heisenberg/${ref}"
  done
}

test_skill_install_default_dir() {
  run "${HB}" skill install
  assert_rc 0
  assert_file "${HOME}/.claude/skills/heisenberg/SKILL.md"
  assert_file "${HOME}/.claude/skills/heisenberg/references/tools.md"
  assert_contains "${OUT}" "installed the heisenberg skill: $(cd "${HOME}" && pwd)/.claude/skills/heisenberg"
  run diff -r "${HB_HOME}/skills/heisenberg" "${HOME}/.claude/skills/heisenberg"
  assert_rc 0
}

test_skill_install_refuses_to_overwrite_without_force() {
  "${HB}" skill install --dir "${WORK}/skills" >/dev/null
  echo "local edit" >>"${WORK}/skills/heisenberg/SKILL.md"
  run "${HB}" skill install --dir "${WORK}/skills"
  assert_rc 1
  assert_contains "${OUT}" "already exists"
  assert_contains "$(cat "${WORK}/skills/heisenberg/SKILL.md")" "local edit"
  run "${HB}" skill install --dir "${WORK}/skills" --force
  assert_rc 0
  assert_not_contains "$(cat "${WORK}/skills/heisenberg/SKILL.md")" "local edit"
  assert_eq "" "$(find "${WORK}/skills" -name '.heisenberg.tmp.*')"
}

test_skill_install_force_never_removes_something_else() {
  mkdir -p "${WORK}/skills/heisenberg"
  echo "mine" >"${WORK}/skills/heisenberg/notes.txt"
  run "${HB}" skill install --dir "${WORK}/skills" --force
  assert_rc 1
  assert_contains "${OUT}" "not a copy of this skill"
  assert_file "${WORK}/skills/heisenberg/notes.txt"
}

test_skill_install_relative_dir_and_bad_options() {
  run "${HB}" skill install --dir rel/skills
  assert_rc 0
  assert_file "${WORK}/rel/skills/heisenberg/SKILL.md"
  assert_contains "${OUT}" "$(cd "${WORK}" && pwd)/rel/skills/heisenberg"
  run "${HB}" skill install --dir
  assert_rc 1
  run "${HB}" skill install --bogus
  assert_rc 1
  assert_contains "${OUT}" "unknown option: --bogus"
  run "${HB}" skill
  assert_rc 1
  assert_contains "${OUT}" "usage: hb skill install"
}

test_skill_needs_no_manifest() {
  write_manifest '{"name": "broken", "app": {"prot": 1}}'
  run "${HB}" skill path
  assert_rc 0
}

test_agent_files_carry_no_private_names() {
  local hits
  hits="$(grep -rniE 'users/[a-z]+/|/home/[a-z]+/' "${HB_HOME}/mcp" "${HB_HOME}/skills" "${HB_HOME}/docs/agents.md" || true)"
  assert_eq "" "${hits}" "no absolute home paths in shipped agent files"
}
