# hb-command: doctor
# hb-summary: Check this Mac is ready to host the backend
# hb-config:  required
# hb-usage:   hb doctor [--strict]
# hb-help:    Read-only. Checks the platform, tools, Docker and its VM size, free
# hb-help:    disk, the secrets file, ports, power settings and the tunnel, and
# hb-help:    says how to fix each problem. Exits 1 when something would stop a
# hb-help:    deploy; with --strict, warnings count too.

hb_use nodejs

_doc_ok=0; _doc_warn=0; _doc_bad=0

_ok()   { _doc_ok=$((_doc_ok + 1));     printf '  %sok%s    %s\n' "${HB_GREEN}" "${HB_RESET}" "$1"; }
_warn() { _doc_warn=$((_doc_warn + 1)); printf '  %swarn%s  %s\n' "${HB_YELLOW}" "${HB_RESET}" "$1"; [[ -z "${2:-}" ]] || hb_hint "  fix: $2"; }
_bad()  { _doc_bad=$((_doc_bad + 1));   printf '  %sFAIL%s  %s\n' "${HB_RED}" "${HB_RESET}" "$1"; [[ -z "${2:-}" ]] || hb_hint "  fix: $2"; }
_note() { printf '  %sinfo%s  %s\n' "${HB_DIM}" "${HB_RESET}" "$1"; }

# Size like 1g / 512m / 64k -> megabytes.
_doc_mb() {
  local v="$1" n="${1%[kmgKMG]}"
  case "${v}" in
    *[gG]) echo $((n * 1024)) ;;
    *[mM]) echo "${n}" ;;
    *[kK]) echo $((n / 1024)) ;;
    *) echo $((n / 1048576)) ;;
  esac
}

_doc_platform() {
  local os arch ver
  os="$(uname -s)"; arch="$(uname -m)"
  if [[ "${os}" != "Darwin" ]]; then
    _bad "this is ${os}; Heisenberg v0.1 supports macOS only" "Linux support is planned for v2"
    return
  fi
  ver="$(sw_vers -productVersion 2>/dev/null || echo '?')"
  if [[ "${arch}" == "arm64" ]]; then
    _ok "macOS ${ver} on Apple Silicon"
  else
    _warn "macOS ${ver} on ${arch}; tested on Apple Silicon only"
  fi
}

_doc_tools() {
  local t
  for t in git curl openssl; do
    if hb_have "${t}"; then _ok "${t} installed"; else _bad "${t} not found" "install the Xcode command line tools: xcode-select --install"; fi
  done
  if hb_have "${HB_DOCKER_BIN}"; then _ok "docker installed"; else _bad "docker not found (${HB_DOCKER_BIN})" "install Docker Desktop: https://docs.docker.com/desktop/setup/install/mac-install/"; fi
  if hb_have "${HB_CLOUDFLARED_BIN}"; then _ok "cloudflared installed"; else _warn "cloudflared not found; needed to put the backend on the internet" "brew install cloudflared"; fi
  if hb_have "${HB_NODE_BIN}"; then
    local nv; nv="$("${HB_NODE_BIN}" -p 'process.versions.node' 2>/dev/null || true)"
    if hb_node_version_ok "${nv}"; then _ok "node ${nv} (resource governor, hb dash, hb mcp)"
    else _warn "node ${nv:-?}: the governor runs, but hb dash and hb mcp need ${HB_NODE_MIN} or later" "brew upgrade node"; fi
  else
    _warn "node not found; the resource governor, hb dash and hb mcp will not run" "brew install node"
  fi
  if [[ "${HB_CI_GATE}" == "required" || "${HB_INCIDENTS}" == "github" ]]; then
    if ! hb_have "${HB_GH_BIN}"; then
      _bad "gh not found; the CI gate and incident reports need it" "brew install gh && gh auth login"
    elif "${HB_GH_BIN}" auth status >/dev/null 2>&1; then
      _ok "gh installed and signed in"
    else
      _bad "gh is not signed in" "gh auth login"
    fi
  fi
}

_doc_docker() {
  hb_have "${HB_DOCKER_BIN}" || return 0
  local info mem cpus
  if ! info="$("${HB_DOCKER_BIN}" info --format '{{.MemTotal}} {{.NCPU}}' 2>/dev/null)"; then
    _bad "the Docker daemon is not running" "open -a Docker"
    return
  fi
  _ok "Docker daemon running"
  mem="${info%% *}"; cpus="${info##* }"
  local mem_mb=$((mem / 1048576)) need_mb
  # Two app colours side by side during a deploy, plus nginx, plus Redis when on,
  # plus headroom for the VM itself.
  need_mb=$(( 2 * $(_doc_mb "${HB_APP_MEMORY}") + 256 + 512 ))
  hb_is_on "${HB_REDIS}" && need_mb=$((need_mb + $(_doc_mb "${HB_REDIS_MEMORY_LIMIT}")))
  if ((mem_mb >= need_mb)); then
    _ok "Docker VM memory ${mem_mb} MB (a deploy needs about ${need_mb} MB)"
  else
    _bad "Docker VM memory ${mem_mb} MB; a deploy needs about ${need_mb} MB (two app copies at resources.memory ${HB_APP_MEMORY})" \
      "raise it in Docker Desktop > Settings > Resources, or lower HB_APP_MEMORY"
  fi
  if awk -v have="${cpus}" -v want="${HB_APP_CPUS}" 'BEGIN { exit !(have >= want) }'; then
    _ok "Docker VM CPUs ${cpus} (app ceiling ${HB_APP_CPUS})"
  else
    _warn "Docker VM has ${cpus} CPUs, below resources.cpus (${HB_APP_CPUS})" "raise CPUs in Docker Desktop, or lower resources.cpus"
  fi
}

_doc_disk() {
  local line avail_kb cap
  line="$(df -k "${HOME}" | awk 'NR == 2')"
  avail_kb="$(awk '{ print $4 }' <<<"${line}")"
  cap="$(awk '{ print $5 }' <<<"${line}" | tr -d '%')"
  local avail_gb=$((avail_kb / 1048576))
  if ((avail_gb < HB_DOCTOR_MIN_FREE_GB)); then
    _bad "${avail_gb} GB free on the disk holding ${HOME} (${cap}% used); want at least ${HB_DOCTOR_MIN_FREE_GB} GB" \
      "docker system df shows what Docker can reclaim; docker builder prune clears the build cache"
  elif ((cap >= 90)); then
    _warn "${avail_gb} GB free but the disk is ${cap}% full" "docker system df; docker builder prune"
  else
    _ok "${avail_gb} GB free disk (${cap}% used)"
  fi
}

_doc_env_file() {
  if [[ ! -f "${HB_ENV_FILE}" ]]; then
    _bad "secrets file ${HB_ENV_FILE} does not exist" "hb init creates it"
    return
  fi
  local mode owner
  mode="$(hb_file_mode "${HB_ENV_FILE}")"
  owner="$(stat -f %Su "${HB_ENV_FILE}" 2>/dev/null || stat -c %U "${HB_ENV_FILE}" 2>/dev/null || echo '?')"
  if [[ "${mode}" != "600" && "${mode}" != "400" ]]; then
    _bad "${HB_ENV_FILE} is mode ${mode}; secrets must be readable by you alone" "chmod 600 ${HB_ENV_FILE}"
  elif [[ "${owner}" != "$(id -un)" ]]; then
    _bad "${HB_ENV_FILE} is owned by ${owner}, not $(id -un)" "chown $(id -un) ${HB_ENV_FILE}"
  else
    _ok "secrets file ${HB_ENV_FILE} (mode ${mode})"
  fi
  if hb_is_on "${HB_REDIS}"; then
    local pw
    pw="$(hb_env_get "${HB_ENV_FILE}" REDIS_PASSWORD || true)"
    if [[ "${pw}" =~ ^[A-Fa-f0-9]{32,}$ ]]; then
      _ok "REDIS_PASSWORD set"
    else
      _bad "redis.enabled but REDIS_PASSWORD in ${HB_ENV_FILE} is missing or under 32 hex characters" "openssl rand -hex 32"
    fi
  fi
}

_doc_ports() {
  hb_have lsof || return 0
  local port who
  for port in "${HB_GATEWAY_PORT}" "${HB_ADMIN_PORT}"; do
    who="$(lsof +c 0 -nP -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null | awk 'NR == 2 { print $1 }' || true)"
    if [[ -z "${who}" ]]; then
      _ok "port ${port} free"
    elif [[ "${who}" == com.docke* || "${who}" == docker* || "${who}" == vpnkit* ]] \
         && "${HB_DOCKER_BIN}" ps --format '{{.Names}}' 2>/dev/null | grep -q "^${HB_COMPOSE_PROJECT}-nginx"; then
      _ok "port ${port} held by this app's gateway"
    else
      _bad "port ${port} is already in use by ${who}" "stop it, or set ports.gateway / ports.admin in heisenberg.json"
    fi
  done
}

_doc_power() {
  hb_have pmset || return 0
  local settings
  settings="$(pmset -g 2>/dev/null || true)"
  if grep -qE '^[[:space:]]*autorestart[[:space:]]+1' <<<"${settings}"; then
    _ok "restarts by itself after a power cut"
  else
    _warn "does not restart by itself after a power cut" "sudo pmset -a autorestart 1"
  fi
  if pmset -g batt 2>/dev/null | grep -q "Battery Power"; then
    _note "running on battery"
  fi
  _note "the backend is offline whenever this Mac sleeps; hb pause takes it offline on purpose"
  if hb_have fdesetup && fdesetup status 2>/dev/null | grep -q "On"; then
    _note "FileVault is on: after a reboot, Docker starts only once someone logs in"
  fi
}

_doc_tunnel() {
  if [[ -f "${HB_TUNNEL_CONFIG}" ]]; then
    _ok "tunnel configured (${HB_TUNNEL_CONFIG})"
  else
    _warn "no tunnel yet; the backend is not reachable from the internet" "hb tunnel setup"
  fi
}

_doc_config() {
  _ok "configuration valid (${HB_CONFIG_FILE})"
  if [[ -z "${HB_GIT_URL}" ]]; then
    _bad "source.git is not set; deploys need a repository" "set source.git in ${HB_CONFIG_FILE}"
  fi
  if [[ "${HB_CI_GATE}" == "off" ]]; then
    _warn "ci.required is false: any commit on ${HB_BRANCH} is deployed, passing CI or not" "set ci.required to true and ci.check in heisenberg.json"
  else
    _ok "deploys gated on the \"${HB_CI_CHECK_NAME}\" check"
  fi
}

cmd_doctor() {
  local strict=0
  case "${1:-}" in
    --strict) strict=1 ;;
    "") ;;
    *) hb_fail "unknown option: $1 (see: hb help doctor)" ;;
  esac

  printf '%sHeisenberg doctor%s for %s (%s)\n\n' "${HB_BOLD}" "${HB_RESET}" "${HB_APP_NAME}" "${HB_SERVER_NAME}"
  _doc_platform
  _doc_config
  _doc_tools
  _doc_docker
  _doc_disk
  _doc_env_file
  _doc_ports
  _doc_tunnel
  _doc_power

  printf '\n  %d ok, %d warnings, %d problems\n' "${_doc_ok}" "${_doc_warn}" "${_doc_bad}"
  ((_doc_bad == 0)) || return 1
  ((strict == 0 || _doc_warn == 0)) || return 1
  return 0
}
