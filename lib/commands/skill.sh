# hb-command: skill
# hb-summary: Install the agent skill that teaches AI agents to operate hb
# hb-config:  none
# hb-usage:   hb skill install [--dir DIR] [--force] | path
# hb-help:    The skill (skills/heisenberg) is an Agent Skill: a SKILL.md that
# hb-help:    agents such as Claude Code load when the task is operating,
# hb-help:    deploying, debugging or configuring an app hosted with hb.
# hb-help:
# hb-help:      install   copy it to DIR/heisenberg (default DIR: ~/.claude/skills).
# hb-help:                An existing copy is left alone unless --force is given;
# hb-help:                after updating Heisenberg, run it again with --force.
# hb-help:      path      print where the skill is in this checkout
# hb-help:
# hb-help:    For a single project, install into its .claude/skills instead:
# hb-help:      hb skill install --dir .claude/skills

_SKILL_NAME="heisenberg"

cmd_skill() {
  local sub="${1:-}"
  (($#)) && shift
  case "${sub}" in
    install) _skill_install "$@" ;;
    path)    (($# == 0)) || hb_fail "hb skill path takes no options"; _skill_source ;;
    "")      hb_fail "usage: hb skill install [--dir DIR] [--force] | path" ;;
    *)       hb_fail "unknown subcommand: ${sub} (see: hb help skill)" ;;
  esac
}

_skill_source() { printf '%s\n' "${HB_HOME}/skills/${_SKILL_NAME}"; }

_skill_install() {
  local dir="${HOME}/.claude/skills" force=0
  while (($#)); do
    case "$1" in
      --dir)   [[ $# -ge 2 && -n "$2" ]] || hb_fail "--dir needs a directory"; dir="$2"; shift 2 ;;
      --dir=*) dir="${1#--dir=}"; [[ -n "${dir}" ]] || hb_fail "--dir needs a directory"; shift ;;
      --force) force=1; shift ;;
      *)       hb_fail "unknown option: $1 (see: hb help skill)" ;;
    esac
  done

  local src="${HB_HOME}/skills/${_SKILL_NAME}"
  [[ -f "${src}/SKILL.md" ]] || hb_fail "the skill is missing from this checkout: ${src}/SKILL.md"
  mkdir -p "${dir}" || hb_fail "cannot create ${dir}"
  dir="$(cd "${dir}" && pwd)"
  local dest="${dir}/${_SKILL_NAME}"

  if [[ -e "${dest}" || -L "${dest}" ]]; then
    ((force)) || hb_fail "${dest} already exists; hb skill install --force replaces it"
    # Only ever replace a skill: a directory with a SKILL.md naming this one.
    [[ -d "${dest}" && ! -L "${dest}" ]] && grep -q "^name: ${_SKILL_NAME}\$" "${dest}/SKILL.md" 2>/dev/null \
      || hb_fail "${dest} is not a copy of this skill; move it away first"
    rm -rf "${dest}"
  fi

  # Copy into a temporary sibling first, so a failed copy never leaves half a skill.
  local tmp="${dir}/.${_SKILL_NAME}.tmp.$$"
  rm -rf "${tmp}"
  cp -R "${src}" "${tmp}" || { rm -rf "${tmp}"; hb_fail "could not copy the skill to ${dir}"; }
  mv "${tmp}" "${dest}"
  hb_info "installed the ${_SKILL_NAME} skill: ${dest}"
  hb_hint "agents load it when a task involves hb; hb mcp config shows how to give them the MCP tools too"
}
