# Shared helpers. Sourced by bin/hb and every command; never executed.
# shellcheck shell=bash disable=SC2034
# SC2034 is off for this file: it sets HB_VERSION and the colour codes, which other modules print with.
#
# Compatibility contract: everything here runs on the bash that ships with
# macOS (3.2) and BSD userland. That means no associative arrays, no mapfile,
# no ${var,,}, and empty arrays expanded as ${a[@]+"${a[@]}"} under `set -u`.

HB_VERSION="$(cat "${HB_HOME}/VERSION" 2>/dev/null || echo 0.0.0)"

# --- Output -------------------------------------------------------------------
# Colour only on a terminal, and never when NO_COLOR is set (no-color.org).
if [[ -t 1 && -z "${NO_COLOR:-}" && "${HB_NO_COLOR:-}" != "1" ]]; then
  HB_BOLD=$'\033[1m'; HB_RED=$'\033[31m'; HB_GREEN=$'\033[32m'
  HB_YELLOW=$'\033[33m'; HB_DIM=$'\033[2m'; HB_RESET=$'\033[0m'
else
  HB_BOLD=""; HB_RED=""; HB_GREEN=""; HB_YELLOW=""; HB_DIM=""; HB_RESET=""
fi

hb_step() { printf '\n%s==>%s %s%s%s\n' "${HB_GREEN}" "${HB_RESET}" "${HB_BOLD}" "$*" "${HB_RESET}"; }
hb_info() { printf '    %s\n' "$*"; }
hb_warn() { printf '    %s!%s %s\n' "${HB_YELLOW}" "${HB_RESET}" "$*"; }
hb_hint() { printf '    %s%s%s\n' "${HB_DIM}" "$*" "${HB_RESET}"; }
hb_fail() { printf '\n%serror:%s %s\n' "${HB_RED}" "${HB_RESET}" "$*" >&2; exit 1; }

# Indents a command's output under the step that ran it.
hb_indent() { sed 's/^/    /'; }

# --- Modules ----------------------------------------------------------------------
# Every library file under lib/ is a module, loaded at most once:
#   hb_use state compose probe
# A module lists what it needs at its top with hb_use, so a command names only
# what it uses directly and the loader pulls in the rest.
_HB_LOADED=" core "
hb_use() {
  local m
  for m in "$@"; do
    case "${_HB_LOADED}" in *" ${m} "*) continue ;; esac
    [[ -f "${HB_HOME}/lib/${m}.sh" ]] || hb_fail "internal: no module lib/${m}.sh"
    _HB_LOADED+="${m} "
    # shellcheck disable=SC1090
    source "${HB_HOME}/lib/${m}.sh"
  done
}

# --- Small utilities ----------------------------------------------------------
hb_have() { command -v "$1" >/dev/null 2>&1; }

hb_require_bin() {
  hb_have "$1" || hb_fail "$1 is not installed or not on PATH. ${2:-}"
}

# True for the literal values the config treats as "on".
hb_is_on() {
  case "$1" in on|yes|true|1|required) return 0 ;; *) return 1 ;; esac
}

# Seconds since a file was last modified (BSD stat first, GNU as a fallback).
hb_file_age() {
  local m
  m="$(stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0)"
  echo $(( $(date +%s) - m ))
}

# Octal permission bits of a file, e.g. 600.
hb_file_mode() {
  stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1" 2>/dev/null || echo ""
}

hb_now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# --- Templates ----------------------------------------------------------------
# Renders __PLACEHOLDER__ tokens in a template:
#   hb_render_template SRC DEST __NAME__ value [__OTHER__ value ...]
# Values are escaped for sed, so '&', '|' and '\' in a value come out literally.
# Any token left unresolved is an error: a half-rendered config must never be
# written where a service would load it.
hb_render_template() {
  local src="$1" dest="$2"; shift 2
  local args=() value tmp
  while (($#)); do
    value="$(printf '%s' "$2" | sed -e 's/[\\&|]/\\&/g')"
    args+=(-e "s|$1|${value}|g")
    shift 2
  done
  tmp="${dest}.tmp.$$"
  sed ${args[@]+"${args[@]}"} "${src}" >"${tmp}"
  if grep -qE '__[A-Z][A-Z0-9_]*__' "${tmp}"; then
    grep -nE '__[A-Z][A-Z0-9_]*__' "${tmp}" >&2
    rm -f "${tmp}"
    hb_fail "unresolved placeholders rendering ${src}"
  fi
  mv "${tmp}" "${dest}"
}

# Reads one KEY=value from a dotenv-style file without sourcing it (the file may
# hold secrets and must never be executed). Strips one layer of matching quotes.
hb_env_get() {
  local file="$1" key="$2" line
  [[ -f "${file}" ]] || return 1
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" "${file}" | tail -1)" || return 1
  line="${line#*=}"
  case "${line}" in
    \"*\") line="${line#\"}"; line="${line%\"}" ;;
    \'*\') line="${line#\'}"; line="${line%\'}" ;;
  esac
  printf '%s' "${line}"
}
