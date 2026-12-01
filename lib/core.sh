# Shared helpers. Sourced by bin/hb and every command; never executed.
# shellcheck shell=bash disable=SC2034
# SC2034 is off for this file: it sets HB_VERSION and the colour codes, which other modules print with.
#
# Compatibility contract: everything here runs on the bash that ships with
# macOS (3.2) and BSD userland, and on Linux with bash and GNU userland. That
# means no associative arrays, no mapfile, no ${var,,}, empty arrays expanded as
# ${a[@]+"${a[@]}"} under `set -u`, and no flag only one userland has: what
# differs between them goes through a helper below.

HB_VERSION="$(cat "${HB_HOME}/VERSION" 2>/dev/null || echo 0.0.0)"

# --- Platform -------------------------------------------------------------------
# darwin or linux. HB_OS overrides the detection so the tests can exercise each
# platform's code on the other (with stubs for its tools).
if [[ -z "${HB_OS:-}" ]]; then
  case "$(uname -s)" in
    Darwin) HB_OS="darwin" ;;
    Linux)  HB_OS="linux" ;;
    *)      HB_OS="unsupported" ;;
  esac
fi

hb_is_macos() { [[ "${HB_OS}" == "darwin" ]]; }
hb_is_linux() { [[ "${HB_OS}" == "linux" ]]; }
hb_os_name()  { if hb_is_macos; then echo "macOS"; else echo "Linux"; fi; }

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
# stat: GNU's -c first. BSD stat rejects -c, while GNU stat ACCEPTS -f (it means
# "file system") and prints something else entirely, so the other order is wrong.
hb_file_age() {
  local m
  m="$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0)"
  echo $(( $(date +%s) - m ))
}

# Octal permission bits of a file, e.g. 600.
hb_file_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null || echo ""
}

hb_file_owner() {
  stat -c %U "$1" 2>/dev/null || stat -f %Su "$1" 2>/dev/null || echo "?"
}

# SHA-256 of a file: sha256sum on Linux, shasum on macOS.
hb_sha256() {
  if hb_have sha256sum; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# The machine's CPU architecture as GitHub Actions names it: arm64 or x64.
hb_arch() {
  local m; m="$(uname -m 2>/dev/null || echo unknown)"
  case "${m}" in
    arm64|aarch64) echo arm64 ;;
    x86_64|amd64)  echo x64 ;;
    *)             echo "${m}" ;;
  esac
}

hb_cpu_count() {
  if hb_have nproc; then nproc; else sysctl -n hw.ncpu 2>/dev/null || echo 1; fi
}

# Free space, in KiB, on the disk holding a path (POSIX df on both userlands).
hb_free_kb() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'; }

# The install hint for a missing tool, per platform.
hb_install_hint() {
  if hb_is_macos; then
    echo "brew install $1"
  else
    case "$1" in
      cloudflared) echo "Install it from Cloudflare's package repository (pkg.cloudflare.com); see docs/linux.md." ;;
      node)        echo "Install Node 22.18 or later (NodeSource, nvm or your distribution); see docs/linux.md." ;;
      *)           echo "Install $1 with your distribution's package manager." ;;
    esac
  fi
}

# Where containers reach this machine, besides through 127.0.0.1.
#
# Docker Desktop (macOS, and Linux) delivers host.docker.internal to the host's
# loopback, so ports published on 127.0.0.1 are enough. Docker Engine does not:
# host.docker.internal (host-gateway) is the default bridge's gateway address,
# and a port bound only to 127.0.0.1 refuses connections there -- measured, on
# Engine 27. So on Engine, what containers must reach (the gateway's admin
# port, cloudflared's metrics) is also bound to that address. It is a host-local
# bridge address, and hb firewall drops it for anything not from a container.
# Prints nothing where the loopback suffices. HB_CONTAINER_HOST_IP overrides.
hb_container_host_ip() {
  if [[ -n "${HB_CONTAINER_HOST_IP+set}" ]]; then printf '%s' "${HB_CONTAINER_HOST_IP}"; return 0; fi
  hb_is_linux || return 0
  local docker="${HB_DOCKER_BIN:-docker}" os ip
  os="$("${docker}" info -f '{{.OperatingSystem}}' 2>/dev/null || true)"
  [[ "${os}" == *"Docker Desktop"* ]] && return 0
  ip="$("${docker}" network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)"
  [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "${ip}"
  return 0
}

# Opens a URL in the desktop's browser. Fails when there is none (a server).
hb_open_url() {
  if hb_is_macos; then open "$1"
  elif hb_have xdg-open && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then xdg-open "$1" >/dev/null 2>&1
  else return 1
  fi
}

# The name of the process listening on a TCP port of this machine, or nothing.
hb_port_owner() {
  local port="$1"
  if hb_have lsof; then
    lsof +c 0 -nP -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null | awk 'NR == 2 { print $1 }' || true
  elif hb_have ss; then
    local line name
    line="$(ss -Hltnp "sport = :${port}" 2>/dev/null | head -1)"
    [[ -n "${line}" ]] || return 0
    # ss names the process only when it is ours; something listening is still worth saying.
    name="$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<<"${line}")"
    echo "${name:-another process}"
  fi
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
