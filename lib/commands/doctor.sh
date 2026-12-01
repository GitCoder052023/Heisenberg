# hb-command: doctor
# hb-summary: Check this machine is ready to host the backend (macOS or Linux)
# hb-config:  required
# hb-usage:   hb doctor [--strict]
# hb-help:    Read-only. Checks the platform, tools, Docker and the memory it can
# hb-help:    use, free disk, the secrets file, ports and the tunnel, and says how
# hb-help:    to fix each problem. On macOS also the power settings; on Linux also
# hb-help:    systemd (user units and lingering), Docker access without sudo,
# hb-help:    time sync and, on a laptop, sleep. Exits 1 when something would stop
# hb-help:    a deploy; with --strict, warnings count too.

hb_use nodejs

_doc_ok=0; _doc_warn=0; _doc_bad=0

# Where Linux describes itself. Overridable so the tests can play any machine
# (they are not settings: nobody needs to point them elsewhere for real).
HB_DOCTOR_OS_RELEASE="${HB_DOCTOR_OS_RELEASE:-/etc/os-release}"
HB_DOCTOR_MEMINFO="${HB_DOCTOR_MEMINFO:-/proc/meminfo}"
HB_DOCTOR_POWER_SUPPLY="${HB_DOCTOR_POWER_SUPPLY:-/sys/class/power_supply}"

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

# Megabytes a deploy needs: two app colours side by side during a deploy, plus
# nginx, plus Redis when on, plus headroom for the VM (or the OS) itself.
_doc_need_mb() {
  local need=$(( 2 * $(_doc_mb "${HB_APP_MEMORY}") + 256 + 512 ))
  hb_is_on "${HB_REDIS}" && need=$((need + $(_doc_mb "${HB_REDIS_MEMORY_LIMIT}")))
  echo "${need}"
}

# How to install a missing tool, in each platform's own words.
_doc_install_hint() {   # tool
  if hb_is_macos; then
    case "$1" in
      git|curl|openssl) echo "install the Xcode command line tools: xcode-select --install" ;;
      docker)      echo "install Docker Desktop: https://docs.docker.com/desktop/setup/install/mac-install/" ;;
      cloudflared) echo "brew install cloudflared" ;;
      node)        echo "brew install node" ;;
      node-old)    echo "brew upgrade node" ;;
      gh)          echo "brew install gh && gh auth login" ;;
    esac
  else
    case "$1" in
      git|curl|openssl) echo "install it with your package manager (sudo apt install $1, sudo dnf install $1 or sudo pacman -S $1)" ;;
      docker)      echo "install Docker Engine: https://docs.docker.com/engine/install/" ;;
      cloudflared) echo "install cloudflared: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/" ;;
      node|node-old) echo "install Node ${HB_NODE_MIN} or later: https://nodejs.org/en/download" ;;
      gh)          echo "install gh (https://github.com/cli/cli#installation), then gh auth login" ;;
    esac
  fi
}

# --- Platform -------------------------------------------------------------------

_doc_platform() {
  if hb_is_macos; then _doc_platform_macos
  elif hb_is_linux; then _doc_platform_linux
  else _bad "this is $(uname -s); Heisenberg supports macOS and Linux"
  fi
}

_doc_platform_macos() {
  local arch ver
  arch="$(uname -m)"
  ver="$(sw_vers -productVersion 2>/dev/null || echo '?')"
  if [[ "${arch}" == "arm64" ]]; then
    _ok "macOS ${ver} on Apple Silicon"
  else
    _warn "macOS ${ver} on ${arch}; tested on Apple Silicon only"
  fi
}

# One KEY from os-release, unquoted.
_doc_os_release() { hb_env_get "${HB_DOCTOR_OS_RELEASE}" "$1" 2>/dev/null || true; }

_doc_platform_linux() {
  local id ver name kernel arch min=""
  kernel="$(uname -r 2>/dev/null || echo '?')"
  arch="$(uname -m 2>/dev/null || echo '?')"
  if [[ ! -r "${HB_DOCTOR_OS_RELEASE}" ]]; then
    _warn "Linux ${kernel} on ${arch}, but ${HB_DOCTOR_OS_RELEASE} is missing; tested on Ubuntu 22.04+, Debian 12+, Fedora and Arch"
    return
  fi
  id="$(_doc_os_release ID)"; ver="$(_doc_os_release VERSION_ID)"
  name="$(_doc_os_release PRETTY_NAME)"; name="${name:-${id:-Linux} ${ver}}"
  case "${id}" in
    ubuntu) min="22.04" ;;
    debian) min="12" ;;
    fedora|arch) min="0" ;;
  esac
  if [[ -z "${min}" ]]; then
    _warn "${name} (kernel ${kernel}, ${arch}): untested; any systemd distribution with Docker should work" \
      "tested on Ubuntu 22.04+, Debian 12+, Fedora and Arch"
  elif [[ -n "${ver}" ]] && ! awk -v have="${ver}" -v want="${min}" 'BEGIN { exit !(have + 0 >= want + 0) }'; then
    _warn "${name} (kernel ${kernel}) is older than the tested ${id} ${min}" "upgrade to ${id} ${min} or later"
  else
    _ok "${name} (kernel ${kernel}, ${arch})"
  fi
  case "${arch}" in
    x86_64|aarch64|arm64) ;;
    *) _warn "${arch}: tested on x86_64 and aarch64 only" ;;
  esac
}

# --- systemd (Linux) --------------------------------------------------------------
# The watcher, the tunnel and the governor are systemd user units on Linux. They
# need a user manager to run in, and lingering to run without a login session:
# without it they stop when the operator logs out and do not start after a
# reboot until someone logs in, which on a server is never.
_doc_systemd() {
  hb_is_linux || return 0
  if ! hb_have systemctl; then
    _bad "systemd not found; hb runs its watcher, tunnel and governor as systemd user units" \
      "use a distribution with systemd (Ubuntu, Debian, Fedora, Arch)"
    return
  fi
  local me; me="$(id -un)"
  if systemctl --user show-environment >/dev/null 2>&1; then
    _ok "systemd user manager answering (systemctl --user)"
  else
    _bad "systemctl --user does not answer: there is no systemd user session for ${me}" \
      "log in as ${me} over ssh or at the console (not su or sudo), or: loginctl enable-linger ${me}"
  fi
  local linger
  linger="$(loginctl show-user "${me}" --property=Linger --value 2>/dev/null || true)"
  if [[ "${linger}" == "yes" ]]; then
    _ok "lingering on: hb's units start at boot, without a login"
  else
    _warn "lingering is off: hb's units stop when ${me} logs out, and start after a reboot only once ${me} logs in" \
      "loginctl enable-linger ${me}"
  fi
}

# --- Tools ------------------------------------------------------------------------

_doc_tools() {
  local t
  for t in git curl openssl; do
    if hb_have "${t}"; then _ok "${t} installed"; else _bad "${t} not found" "$(_doc_install_hint "${t}")"; fi
  done
  if hb_have "${HB_DOCKER_BIN}"; then _ok "docker installed"; else _bad "docker not found (${HB_DOCKER_BIN})" "$(_doc_install_hint docker)"; fi
  if hb_have "${HB_CLOUDFLARED_BIN}"; then _ok "cloudflared installed"; else _warn "cloudflared not found; needed to put the backend on the internet" "$(_doc_install_hint cloudflared)"; fi
  if hb_have "${HB_NODE_BIN}"; then
    local nv; nv="$("${HB_NODE_BIN}" -p 'process.versions.node' 2>/dev/null || true)"
    if hb_node_version_ok "${nv}"; then _ok "node ${nv} (resource governor, hb dash, hb mcp)"
    else _warn "node ${nv:-?}: the governor runs, but hb dash and hb mcp need ${HB_NODE_MIN} or later" "$(_doc_install_hint node-old)"; fi
  else
    _warn "node not found; the resource governor, hb dash and hb mcp will not run" "$(_doc_install_hint node)"
  fi
  if [[ "${HB_CI_GATE}" == "required" || "${HB_INCIDENTS}" == "github" ]]; then
    if ! hb_have "${HB_GH_BIN}"; then
      _bad "gh not found; the CI gate and incident reports need it" "$(_doc_install_hint gh)"
    elif "${HB_GH_BIN}" auth status >/dev/null 2>&1; then
      _ok "gh installed and signed in"
    else
      _bad "gh is not signed in" "gh auth login"
    fi
  fi
}

# --- Docker -------------------------------------------------------------------------

_doc_docker() {
  hb_have "${HB_DOCKER_BIN}" || return 0
  if hb_is_linux; then _doc_docker_linux; else _doc_docker_macos; fi
}

_doc_docker_macos() {
  local info mem cpus
  if ! info="$("${HB_DOCKER_BIN}" info --format '{{.MemTotal}} {{.NCPU}}' 2>/dev/null)"; then
    _bad "the Docker daemon is not running" "open -a Docker"
    return
  fi
  _ok "Docker daemon running"
  mem="${info%% *}"; cpus="${info##* }"
  local mem_mb=$((mem / 1048576)) need_mb
  need_mb="$(_doc_need_mb)"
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

# Total RAM from /proc/meminfo, in MB; empty when it cannot be read.
_doc_meminfo_mb() {
  awk '$1 == "MemTotal:" { printf "%d", $2 / 1024; exit }' "${HB_DOCTOR_MEMINFO}" 2>/dev/null || true
}

# Linux runs either Docker Engine (containers share the host's kernel and all
# of its memory) or Docker Desktop for Linux (a VM, sized in its settings, as
# on the Mac). The memory a deploy can use is the host's on Engine and the
# VM's on Desktop, so the check reads whichever applies.
_doc_docker_linux() {
  local me info mem cpus os desktop=0
  me="$(id -un)"
  if ! info="$("${HB_DOCKER_BIN}" info --format '{{.MemTotal}} {{.NCPU}} {{.OperatingSystem}}' 2>&1)"; then
    # The usual cause on a fresh install is not a stopped daemon but a user
    # outside the docker group; the fixes differ, so tell them apart.
    if grep -qi 'permission denied' <<<"${info}"; then
      _bad "${me} cannot reach the Docker daemon without sudo (hb never runs docker with sudo)" \
        "sudo usermod -aG docker ${me}, then log out and back in"
    else
      _bad "the Docker daemon is not running" \
        "sudo systemctl enable --now docker (Docker Desktop for Linux: start Docker Desktop)"
    fi
    return
  fi
  read -r mem cpus os <<<"${info}"
  [[ "${os}" == *"Docker Desktop"* ]] && desktop=1
  if ((desktop)); then
    _ok "Docker Desktop running, reachable without sudo"
  else
    _ok "Docker Engine running, reachable by ${me} without sudo"
  fi

  local compose
  compose="$("${HB_DOCKER_BIN}" compose version --short 2>/dev/null || true)"
  compose="${compose#v}"
  if [[ "${compose}" =~ ^([2-9]|[1-9][0-9]+)\. ]]; then
    _ok "docker compose ${compose}"
  else
    _bad "docker compose v2 not found${compose:+ (found ${compose})}; hb runs every stack with it" \
      "install the Compose plugin: sudo apt install docker-compose-plugin (or dnf/pacman), see https://docs.docker.com/compose/install/linux/"
  fi

  local mem_mb need_mb what
  need_mb="$(_doc_need_mb)"
  if ((desktop)); then
    what="Docker VM memory"; mem_mb=$((${mem:-0} / 1048576))
  else
    what="memory"; mem_mb="$(_doc_meminfo_mb)"
    [[ "${mem_mb}" =~ ^[0-9]+$ ]] || mem_mb=$((${mem:-0} / 1048576))
  fi
  if ((mem_mb >= need_mb)); then
    _ok "${what} ${mem_mb} MB (a deploy needs about ${need_mb} MB)"
  elif ((desktop)); then
    _bad "Docker VM memory ${mem_mb} MB; a deploy needs about ${need_mb} MB (two app copies at resources.memory ${HB_APP_MEMORY})" \
      "raise it in Docker Desktop > Settings > Resources, or lower HB_APP_MEMORY"
  else
    _bad "${mem_mb} MB of memory; a deploy needs about ${need_mb} MB (two app copies at resources.memory ${HB_APP_MEMORY})" \
      "lower HB_APP_MEMORY, or run on a machine with more memory"
  fi
  local where="this machine has"; ((desktop)) && where="the Docker VM has"
  if awk -v have="${cpus}" -v want="${HB_APP_CPUS}" 'BEGIN { exit !(have >= want) }'; then
    _ok "${cpus} CPUs (app ceiling ${HB_APP_CPUS})"
  else
    _warn "${where} ${cpus} CPUs, below resources.cpus (${HB_APP_CPUS})" "lower resources.cpus"
  fi
}

# --- Disk, secrets, ports -------------------------------------------------------------

_doc_disk() {
  local avail_kb cap
  avail_kb="$(hb_free_kb "${HOME}")"
  cap="$(df -Pk "${HOME}" 2>/dev/null | awk 'NR == 2 { print $5 }' | tr -d '%')"
  [[ "${avail_kb}" =~ ^[0-9]+$ ]] || { _warn "could not read the free space on the disk holding ${HOME}"; return; }
  [[ "${cap}" =~ ^[0-9]+$ ]] || cap=0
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
  owner="$(hb_file_owner "${HB_ENV_FILE}")"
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
  if ! hb_have lsof && ! hb_have ss; then
    _note "neither lsof nor ss is installed, so the ports were not checked"
    return 0
  fi
  local port who
  for port in "${HB_GATEWAY_PORT}" "${HB_ADMIN_PORT}"; do
    who="$(hb_port_owner "${port}")"
    if [[ -z "${who}" ]]; then
      _ok "port ${port} free"
    # Docker Desktop's backend or vpnkit on macOS, docker-proxy on Linux; and
    # ss names no process it does not own, which docker-proxy (root's) is not.
    elif [[ "${who}" == com.docke* || "${who}" == docker* || "${who}" == vpnkit* || "${who}" == "another process" ]] \
         && "${HB_DOCKER_BIN}" ps --format '{{.Names}}' 2>/dev/null | grep -q "^${HB_COMPOSE_PROJECT}-nginx"; then
      _ok "port ${port} held by this app's gateway"
    else
      _bad "port ${port} is already in use by ${who}" "stop it, or set ports.gateway / ports.admin in heisenberg.json"
    fi
  done
}

# --- Clock (Linux) -------------------------------------------------------------------
# macOS keeps its clock in sync on its own. A Linux server may not, and a clock
# that drifts breaks TLS, GitHub's API (and so the CI gate) and log timelines.
_doc_time() {
  hb_is_linux || return 0
  if ! hb_have timedatectl; then
    _note "timedatectl not found; make sure the clock is kept in sync (NTP)"
    return 0
  fi
  local synced
  synced="$(timedatectl show --property=NTPSynchronized --value 2>/dev/null || true)"
  case "${synced}" in
    yes) _ok "clock synchronised (NTP)" ;;
    no)  _warn "the clock is not synchronised: TLS, GitHub's API and log times go wrong once it drifts" "sudo timedatectl set-ntp true" ;;
    *)   _note "could not tell whether the clock is synchronised (timedatectl show)" ;;
  esac
}

_doc_tunnel() {
  if [[ -f "${HB_TUNNEL_CONFIG}" ]]; then
    _ok "tunnel configured (${HB_TUNNEL_CONFIG})"
  else
    _warn "no tunnel yet; the backend is not reachable from the internet" "hb tunnel setup"
  fi
}

# --- Power ----------------------------------------------------------------------------

_doc_power() {
  if hb_is_linux; then _doc_power_linux; else _doc_power_macos; fi
}

_doc_power_macos() {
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

# A laptop suspends when its lid closes or it sits idle, and a suspended
# machine serves nothing. Masking the sleep targets (hb harden --no-sleep) is
# the fix; a machine without a battery is told once, as on the Mac.
_doc_power_linux() {
  local d battery="" t masked=1
  for d in "${HB_DOCTOR_POWER_SUPPLY}"/*; do
    [[ "$(cat "${d}/type" 2>/dev/null || true)" == "Battery" ]] && battery="${d##*/}"
  done
  if hb_have systemctl; then
    for t in sleep suspend hibernate hybrid-sleep; do
      [[ "$(systemctl is-enabled "${t}.target" 2>/dev/null || true)" == "masked" ]] || masked=0
    done
  else
    masked=0
  fi
  if ((masked)); then
    _ok "sleep is off (the sleep, suspend and hibernate targets are masked)"
  elif [[ -n "${battery}" ]]; then
    _warn "this machine has a battery (${battery}): whenever it sleeps, the backend is offline" "sudo hb harden --apply --no-sleep"
  else
    _note "the backend is offline whenever this machine sleeps; hb pause takes it offline on purpose"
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
  _doc_systemd
  _doc_tools
  _doc_docker
  _doc_disk
  _doc_env_file
  _doc_ports
  _doc_time
  _doc_tunnel
  _doc_power

  printf '\n  %d ok, %d warnings, %d problems\n' "${_doc_ok}" "${_doc_warn}" "${_doc_bad}"
  ((_doc_bad == 0)) || return 1
  ((strict == 0 || _doc_warn == 0)) || return 1
  return 0
}
