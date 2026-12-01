# Finding, loading and validating heisenberg.json, the manifest.
# shellcheck shell=bash
#
# The manifest is JSON, read by lib/manifest.js against
# schema/heisenberg.schema.json. The schema maps every manifest key to the HB_*
# variable the modules use, so everything past loading works on plain shell
# variables.
#
# On macOS the reader runs on the system's built-in JavaScript (osascript), so
# nothing has to be installed; on Linux it runs on Node.

HB_MANIFEST_NAME="heisenberg.json"
HB_SCHEMA_FILE="${HB_HOME}/schema/heisenberg.schema.json"
HB_OSASCRIPT_BIN="${HB_OSASCRIPT_BIN:-/usr/bin/osascript}"

# osascript or node; HB_JS_ENGINE picks one (the tests run both).
hb_js_engine() {
  if [[ -n "${HB_JS_ENGINE:-}" ]]; then echo "${HB_JS_ENGINE}"
  elif hb_is_macos && [[ -x "${HB_OSASCRIPT_BIN}" ]]; then echo osascript
  else echo node
  fi
}

# Runs lib/manifest.js; its first output line is "#ok" or "#error". Prints the
# rest, and returns 1 on "#error" (the problems are then the printed lines).
hb_manifest() {
  local cmd="$1" out status engine node
  shift
  engine="$(hb_js_engine)"
  if [[ "${engine}" == "osascript" ]]; then
    out="$("${HB_OSASCRIPT_BIN}" -l JavaScript "${HB_HOME}/lib/manifest.js" \
      "${cmd}" "$(cat "${HB_SCHEMA_FILE}")" "$@")" || hb_fail "could not run lib/manifest.js (osascript failed)"
  else
    node="${HB_NODE_BIN:-node}"
    hb_have "${node}" || hb_fail "node not found: on $(hb_os_name) hb reads heisenberg.json with Node (install Node 22.18 or later: https://nodejs.org/en/download)"
    out="$("${node}" "${HB_HOME}/lib/manifest.js" "${cmd}" "$(cat "${HB_SCHEMA_FILE}")" "$@")" \
      || hb_fail "could not run lib/manifest.js (node failed)"
  fi
  status="${out%%$'\n'*}"
  [[ "${out}" == *$'\n'* ]] && out="${out#*$'\n'}" || out=""
  printf '%s' "${out}"
  case "${status}" in
    "#ok") return 0 ;;
    "#error") return 1 ;;
    *) hb_fail "lib/manifest.js answered something unexpected: ${status}" ;;
  esac
}

# The manifest, in order: --config, $HB_CONFIG, ./heisenberg.json.
hb_find_config() {
  if [[ -n "${HB_CONFIG:-}" ]]; then
    printf '%s' "${HB_CONFIG}"
  elif [[ -f "${PWD}/${HB_MANIFEST_NAME}" ]]; then
    printf '%s' "${PWD}/${HB_MANIFEST_NAME}"
  else
    return 1
  fi
}

# Why no manifest was found, as one line for hb_fail.
hb_no_config_message() {
  if [[ -f "${PWD}/heisenberg.env" ]]; then
    printf '%s' "Heisenberg now reads heisenberg.json, not heisenberg.env. Convert it with: hb config --migrate"
  else
    printf '%s' "no heisenberg.json here. Run 'hb init' to create one, or pass --config FILE."
  fi
}

# Loads settings with the precedence: environment > manifest > defaults.
#
# Exported HB_* variables are snapshotted first and put back after the
# manifest, so HB_SOAK_SECONDS=5 hb deploy wins over the file for one run.
hb_load_config() {
  local file="${1:-}" assignments name i
  # Names and values, not `export -p` text: a value may span lines.
  local env_names=() env_values=()
  for name in $(compgen -e); do
    [[ "${name}" == HB_* ]] || continue
    env_names+=("${name}")
    env_values+=("${!name}")
  done
  # Messages name these by their variable, since that is where they were set.
  HB_ENV_OVERRIDES=" "
  for ((i = 0; i < ${#env_names[@]}; i++)); do HB_ENV_OVERRIDES+="${env_names[i]} "; done
  if [[ -n "${file}" ]]; then
    [[ -f "${file}" ]] || hb_fail "manifest not found: ${file}"
    case "${file}" in
      *.env) hb_fail "${file} is in the old format: Heisenberg now reads heisenberg.json. Convert it with: hb config --migrate ${file}" ;;
    esac
    HB_CONFIG_FILE="$(cd "$(dirname "${file}")" && pwd)/$(basename "${file}")"
    if ! assignments="$(hb_manifest load "$(cat "${file}")")"; then
      {
        printf '\n%serror:%s %s is not a valid manifest\n' "${HB_RED}" "${HB_RESET}" "${HB_CONFIG_FILE}"
        printf '%s\n' "${assignments}" | sed 's/^/    - /'
      } >&2
      exit 1
    fi
    # Every line is HB_NAME='shell-quoted value', the name taken from the schema.
    eval "${assignments}"
  else
    HB_CONFIG_FILE=""
  fi
  for ((i = 0; i < ${#env_names[@]}; i++)); do
    printf -v "${env_names[i]}" '%s' "${env_values[i]}"
  done
  # shellcheck source=defaults.env
  source "${HB_HOME}/lib/defaults.env"
  if [[ -z "${HB_GITHUB_REPO}" ]]; then
    HB_GITHUB_REPO="$(hb_github_repo_from_url "${HB_GIT_URL}")"
  fi
}

# "HB_NAME manifest.path" lines, in schema order.
hb_config_keymap() { hb_manifest keys; }

# The manifest path of a setting, or the name itself if it has none.
hb_config_path_of() {
  local env path
  while read -r env path; do
    [[ "${env}" == "$1" ]] && { printf '%s' "${path}"; return 0; }
  done < <(hb_config_keymap)
  printf '%s' "$1"
}

# The setting a manifest path stands for (app.port -> HB_APP_PORT).
hb_config_env_of() {
  local env path
  while read -r env path; do
    [[ "${path}" == "$1" ]] && { printf '%s' "${env}"; return 0; }
  done < <(hb_config_keymap)
  return 1
}

# Rewrites the HB_* names in messages (stdin) as manifest paths, longest name
# first so HB_APP_CPUS_MIN is not read as HB_APP_CPUS followed by _MIN. A
# setting overridden from the environment keeps its variable name.
hb_config_label() {
  local map line env path
  map="$(hb_config_keymap | awk '{ print length($1), $0 }' | sort -rn | cut -d' ' -f2-)"
  while IFS= read -r line; do
    while read -r env path; do
      [[ "${HB_ENV_OVERRIDES:-}" == *" ${env} "* ]] && continue
      [[ "${line}" == *"${env}"* ]] && line="${line//${env}/${path}}"
    done <<<"${map}"
    printf '%s\n' "${line}"
  done
}

# owner/name from a GitHub clone URL (https or ssh); empty for anything else.
hb_github_repo_from_url() {
  local url="$1" path=""
  case "${url}" in
    https://github.com/*) path="${url#https://github.com/}" ;;
    git@github.com:*)     path="${url#git@github.com:}" ;;
    ssh://git@github.com/*) path="${url#ssh://git@github.com/}" ;;
    *) return 0 ;;
  esac
  path="${path%.git}"
  path="${path%/}"
  [[ "${path}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && printf '%s' "${path}"
  return 0
}

# Every setting name, in the order defaults.env documents them.
hb_config_keys() {
  grep -oE '^HB_[A-Z0-9_]+' "${HB_HOME}/lib/defaults.env" | awk '!seen[$0]++'
}

# A value as a JSON string. Settings hold no control characters but the newline
# (envPolicy's rules), tab and carriage return, which are escaped here.
hb_json_string() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '"%s"' "${s}"
}

# Every setting as one JSON object, plus where it came from: what the dashboard
# and the MCP server read, so they never parse hb's human output.
hb_print_config_json() {
  local key sep=""
  printf '{"HB_HOME":%s,"HB_VERSION":%s,"HB_CONFIG_FILE":%s' \
    "$(hb_json_string "${HB_HOME}")" "$(hb_json_string "${HB_VERSION}")" "$(hb_json_string "${HB_CONFIG_FILE}")"
  sep=","
  while IFS= read -r key; do
    printf '%s"%s":%s' "${sep}" "${key}" "$(hb_json_string "${!key-}")"
  done < <(hb_config_keys)
  printf '}\n'
}

hb_print_config() {
  local key
  while IFS= read -r key; do
    printf '%s=%s\n' "${key}" "${!key-}"
  done < <(hb_config_keys)
}

# --- Validation -------------------------------------------------------------------
# Collects every problem rather than stopping at the first, so one run of
# `hb config --check` tells the operator everything that is wrong.
HB_CONFIG_ERRORS=()

_hb_bad() { HB_CONFIG_ERRORS+=("$*"); }

_hb_match() {   # name regex message
  local value="${!1-}"
  [[ "${value}" =~ $2 ]] || _hb_bad "$1='${value}': $3"
}

_hb_int() { _hb_match "$1" '^[0-9]+$' "must be a whole number"; }

_hb_port() {
  local value="${!1-}"
  if [[ ! "${value}" =~ ^[0-9]+$ ]] || ((value < 1 || value > 65535)); then
    _hb_bad "$1='${value}': must be a port number between 1 and 65535"
  fi
}

_hb_onoff() { _hb_match "$1" '^(on|off)$' "must be 'on' or 'off'"; }

_hb_path_list() {   # every space-separated entry must start with /
  local name="$1" entry
  for entry in ${!name-}; do
    [[ "${entry}" == /* ]] || _hb_bad "${name}: '${entry}' must start with /"
    [[ "${entry}" =~ ^[A-Za-z0-9/._~-]+$ ]] || _hb_bad "${name}: '${entry}' may contain only letters, digits and / . _ ~ -"
  done
}

hb_validate_config() {
  HB_CONFIG_ERRORS=()

  [[ -n "${HB_APP_NAME}" ]] || _hb_bad "HB_APP_NAME is required"
  [[ -z "${HB_APP_NAME}" ]] || _hb_match HB_APP_NAME '^[a-z][a-z0-9-]{0,30}[a-z0-9]$' \
    "2-32 characters: lowercase letters, digits and dashes, starting with a letter"
  [[ -n "${HB_SERVER_NAME}" ]] || _hb_bad "HB_SERVER_NAME is required (the public hostname, e.g. api.example.com)"
  [[ -z "${HB_SERVER_NAME}" ]] || _hb_match HB_SERVER_NAME '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$' \
    "must be a lowercase hostname such as api.example.com"

  _hb_port HB_APP_PORT
  _hb_port HB_GATEWAY_PORT
  _hb_port HB_ADMIN_PORT
  _hb_port HB_TUNNEL_METRICS_PORT
  _hb_port HB_GRAFANA_PORT
  _hb_port HB_PROMETHEUS_PORT
  _hb_port HB_ALERTMANAGER_PORT
  _hb_port HB_DASH_PORT
  local dupes
  dupes="$(printf '%s\n' "${HB_GATEWAY_PORT}" "${HB_ADMIN_PORT}" "${HB_TUNNEL_METRICS_PORT}" \
    "${HB_GRAFANA_PORT}" "${HB_PROMETHEUS_PORT}" "${HB_ALERTMANAGER_PORT}" "${HB_DASH_PORT}" | sort | uniq -d | tr '\n' ' ')"
  [[ -z "${dupes}" ]] || _hb_bad "host ports must all differ; used twice: ${dupes% }"

  _hb_path_list HB_HEALTH_PATH
  _hb_path_list HB_READY_PATH
  _hb_path_list HB_HOOK_PATHS
  _hb_path_list HB_BLOCKED_PREFIXES
  [[ -n "${HB_APP_METRICS_PATH}" ]] && _hb_path_list HB_APP_METRICS_PATH

  _hb_match HB_RATE '^[0-9]+r/[sm]$' "must look like 50r/s or 600r/m"
  _hb_match HB_HOOK_RATE '^[0-9]+r/[sm]$' "must look like 20r/s or 600r/m"
  local n
  for n in HB_BURST HB_HOOK_BURST HB_CONN_LIMIT HB_IMAGE_KEEP HB_HEALTH_ATTEMPTS \
           HB_WARMUP_PROBES HB_WARMUP_SECONDS HB_SOAK_SECONDS HB_SOAK_PROBES HB_SOAK_MAX_5XX \
           HB_LOCK_WAIT_SECONDS HB_WATCH_INTERVAL HB_SETTLE_SECONDS HB_CI_MAX_WAIT_MINUTES \
           HB_DOCTOR_MIN_FREE_GB HB_APP_PIDS_LIMIT HB_HOST_RESERVE_CPUS \
           HB_LOG_RETENTION_DAYS HB_METRICS_RETENTION_DAYS; do
    _hb_int "${n}"
  done
  [[ "${HB_IMAGE_KEEP}" =~ ^[0-9]+$ ]] && ((HB_IMAGE_KEEP < 2)) && \
    _hb_bad "HB_IMAGE_KEEP='${HB_IMAGE_KEEP}': keep at least 2 images, or a rollback has nowhere to go"
  [[ "${HB_WATCH_INTERVAL}" =~ ^[0-9]+$ ]] && ((HB_WATCH_INTERVAL < 30)) && \
    _hb_bad "HB_WATCH_INTERVAL='${HB_WATCH_INTERVAL}': poll no more often than every 30 seconds"

  _hb_match HB_APP_CPUS '^[0-9]+(\.[0-9]+)?$' "must be a number of CPUs such as 2 or 1.5"
  _hb_match HB_APP_CPUS_MIN '^[0-9]+(\.[0-9]+)?$' "must be a number of CPUs such as 0.5"
  if [[ "${HB_APP_CPUS}" =~ ^[0-9]+(\.[0-9]+)?$ && "${HB_APP_CPUS_MIN}" =~ ^[0-9]+(\.[0-9]+)?$ ]] \
     && awk -v a="${HB_APP_CPUS_MIN}" -v b="${HB_APP_CPUS}" 'BEGIN { exit !(a > b) }'; then
    _hb_bad "HB_APP_CPUS_MIN (${HB_APP_CPUS_MIN}) is above HB_APP_CPUS (${HB_APP_CPUS})"
  fi
  local m
  for m in HB_APP_MEMORY HB_APP_TMPFS_SIZE HB_MAX_BODY HB_REDIS_MEMORY_LIMIT; do
    _hb_match "${m}" '^[0-9]+[kmg]$' "must be a size such as 512m or 2g"
  done
  _hb_match HB_REDIS_MAX_MEMORY '^[0-9]+(kb|mb|gb)$' "must be a Redis size such as 256mb"
  _hb_match HB_REDIS_EVICTION '^(noeviction|allkeys-lru|allkeys-lfu|volatile-lru|volatile-lfu|volatile-ttl|allkeys-random|volatile-random)$' \
    "must be a Redis maxmemory-policy such as noeviction or allkeys-lru"

  for n in HB_APP_READ_ONLY HB_REUSE_TESTED_IMAGE HB_REDIS HB_HSTS HB_EDGE; do
    _hb_onoff "${n}"
  done
  _hb_match HB_CI_GATE '^(required|off)$' "must be 'required' or 'off'"
  _hb_match HB_INCIDENTS '^(github|off)$' "must be 'github' or 'off'"
  if [[ "${HB_CI_GATE}" == "required" ]]; then
    [[ -n "${HB_CI_CHECK_NAME}" ]] || _hb_bad "HB_CI_GATE needs HB_CI_CHECK_NAME (the GitHub check that must pass)"
    [[ -n "${HB_GITHUB_REPO}" ]] || _hb_bad "HB_CI_GATE needs a GitHub repository (HB_GITHUB_REPO, or a github.com HB_GIT_URL)"
  fi
  [[ "${HB_INCIDENTS}" != "github" || -n "${HB_GITHUB_REPO}" ]] || \
    _hb_bad "HB_INCIDENTS needs a GitHub repository (HB_GITHUB_REPO, or a github.com HB_GIT_URL)"
  [[ -z "${HB_GITHUB_REPO}" ]] || _hb_match HB_GITHUB_REPO '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' "must be owner/name"

  _hb_match HB_SUBNET '^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$' "must be an IPv4 CIDR such as 172.28.0.0/16"
  _hb_match HB_ALLOWED_METHODS '^[A-Z]+( [A-Z]+)*$' "must be upper-case HTTP methods separated by spaces"
  [[ -z "${HB_SECURITY_CONTACT}" ]] || _hb_match HB_SECURITY_CONTACT '^[^@[:space:]"]+@[^@[:space:]"]+\.[a-z]{2,}$' "must be an email address"
  [[ "${HB_CSP}" != *'"'* && "${HB_CSP}" != *$'\n'* && "${HB_CSP}" != *'$'* ]] || \
    _hb_bad "HB_CSP may not contain double quotes, \$ or newlines"
  _hb_match HB_NGINX_IMAGE '^[a-z0-9./_-]+(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$' "must be an image reference"
  _hb_match HB_REDIS_IMAGE '^[a-z0-9./_-]+(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$' "must be an image reference"
  _hb_match HB_IMAGE_NAME '^[a-z0-9]+([._/-][a-z0-9]+)*$' "must be a lowercase image name"
  [[ "${HB_READY_MATCH}" != *$'\n'* ]] || _hb_bad "HB_READY_MATCH may not contain newlines"
  _hb_match HB_LABEL_PREFIX '^[a-z0-9]+(\.[a-z0-9-]+)+$' "must be a reverse-DNS prefix such as io.heisenberg"
  _hb_match HB_BRANCH '^[A-Za-z0-9._/-]+$' "must be a branch name"
  [[ -z "${HB_EDGE_ZONE}" ]] || _hb_match HB_EDGE_ZONE '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$' "must be a domain such as example.com"
  [[ -z "${HB_EDGE_KV_ID}" ]] || _hb_match HB_EDGE_KV_ID '^[a-f0-9]{32}$' "must be the 32-character KV namespace id"
  _hb_match HB_EDGE_CHECK_MINUTES '^([1-9]|[1-5][0-9])$' "must be 1-59 (minutes between uptime checks)"
  if [[ "${HB_EDGE}" == "on" && -n "${HB_EDGE_ZONE}" && "${HB_SERVER_NAME}" != *".${HB_EDGE_ZONE}" && "${HB_SERVER_NAME}" != "${HB_EDGE_ZONE}" ]]; then
    _hb_bad "HB_SERVER_NAME (${HB_SERVER_NAME}) is not in HB_EDGE_ZONE (${HB_EDGE_ZONE})"
  fi

  # --- CI runners (optional) -----------------------------------------------------
  # Formats are checked even while the module is off, so turning it on later
  # cannot surface a typo made months earlier.
  _hb_onoff HB_RUNNERS
  _hb_onoff HB_RUNNERS_MACOS
  for n in HB_RUNNERS_COUNT HB_RUNNERS_IDLE_MINUTES HB_RUNNERS_MIN_FREE_GB HB_RUNNERS_LOCK_WAIT_SECONDS; do
    _hb_int "${n}"
  done
  [[ "${HB_RUNNERS_COUNT}" =~ ^[0-9]+$ ]] && ((HB_RUNNERS_COUNT < 1 || HB_RUNNERS_COUNT > 8)) && \
    _hb_bad "HB_RUNNERS_COUNT='${HB_RUNNERS_COUNT}': between 1 and 8 runners (they share the Mac with production)"
  [[ "${HB_RUNNERS_IDLE_MINUTES}" =~ ^[0-9]+$ ]] && ((HB_RUNNERS_IDLE_MINUTES < 1)) && \
    _hb_bad "HB_RUNNERS_IDLE_MINUTES='${HB_RUNNERS_IDLE_MINUTES}': at least 1, or runners stop between a run's jobs"
  _hb_match HB_RUNNERS_MEMORY '^[0-9]+[kmg]$' "must be a size such as 2560m or 3g"
  _hb_match HB_RUNNERS_CPUS '^[0-9]+(\.[0-9]+)?$' "must be a number of CPUs such as 4 or 2.5"
  _hb_match HB_RUNNERS_BUILD_CACHE '^[0-9]+(MB|GB)$' "must be a size such as 8GB or 500MB"
  _hb_match HB_RUNNERS_NAME '^[A-Za-z0-9][A-Za-z0-9._-]{0,50}$' "letters, digits and . _ - (it names the runners on GitHub)"
  _hb_match HB_RUNNERS_LABELS '^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$' "comma-separated labels such as self-hosted,linux,arm64"
  _hb_match HB_RUNNERS_MACOS_LABELS '^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$' "comma-separated labels such as self-hosted,macOS,ARM64"
  _hb_match HB_RUNNERS_PACKAGES '^[a-z0-9.+ -]*$' "Debian package names separated by spaces"
  _hb_match HB_RUNNERS_VERSION '^[0-9]+\.[0-9]+\.[0-9]+$' "must be a runner release such as 2.338.2"
  _hb_match HB_RUNNERS_SHA256_LINUX '^[a-f0-9]{64}$' "must be the release tarball's SHA-256"
  _hb_match HB_RUNNERS_SHA256_LINUX_X64 '^[a-f0-9]{64}$' "must be the release tarball's SHA-256"
  _hb_match HB_RUNNERS_SHA256_MACOS '^[a-f0-9]{64}$' "must be the release tarball's SHA-256"
  [[ "${HB_RUNNERS_MACOS_DIR}" == /* && "${HB_RUNNERS_MACOS_DIR}" != *' '* ]] || \
    _hb_bad "HB_RUNNERS_MACOS_DIR='${HB_RUNNERS_MACOS_DIR}': must be an absolute path without spaces"
  if [[ "${HB_RUNNERS}" == "on" ]]; then
    [[ -n "${HB_GITHUB_REPO}" ]] || \
      _hb_bad "HB_RUNNERS needs a GitHub repository (HB_GITHUB_REPO, or a github.com HB_GIT_URL)"
  elif [[ "${HB_RUNNERS_MACOS}" == "on" ]]; then
    _hb_bad "HB_RUNNERS_MACOS needs HB_RUNNERS (the macOS runner is scaled with the others)"
  fi
  # The native runner exists for jobs that need macOS itself; on Linux there is
  # nothing for it to run on, and the Linux runners already take Linux jobs.
  if [[ "${HB_RUNNERS_MACOS}" == "on" ]] && ! hb_is_macos; then
    _hb_bad "HB_RUNNERS_MACOS: the native macOS runner needs macOS, and this is $(hb_os_name); turn it off (the Linux runners take Linux jobs)"
  fi
  # --- end CI runners ------------------------------------------------------------
  _hb_validate_obs

  local p
  for p in HB_ROOT HB_REPO HB_STATE HB_RENDERED HB_ENV_FILE HB_LOG_DIR; do
    [[ "${!p}" == /* ]] || _hb_bad "${p}='${!p}': must be an absolute path"
    [[ "${!p}" != *' '* ]] || _hb_bad "${p}='${!p}': may not contain spaces (Docker bind mounts and launchd break on them)"
  done

  ((${#HB_CONFIG_ERRORS[@]} == 0))
}

# --- Observability (hb obs) ------------------------------------------------------
# The ports and retention days are checked with the rest above; these are the
# settings only the observability stack reads.
_hb_validate_obs() {
  _hb_match HB_OBS_PROJECT '^[a-z0-9][a-z0-9_-]*$' "must be a compose project name: lowercase letters, digits, - and _"
  [[ "${HB_OBS_PROJECT}" != "${HB_COMPOSE_PROJECT}" ]] || \
    _hb_bad "HB_OBS_PROJECT must differ from HB_COMPOSE_PROJECT: the observability stack is a project of its own"
  [[ "${HB_OBS_ENV_FILE}" == /* && "${HB_OBS_ENV_FILE}" != *' '* ]] || \
    _hb_bad "HB_OBS_ENV_FILE='${HB_OBS_ENV_FILE}': must be an absolute path without spaces"
  local d
  for d in HB_LOG_RETENTION_DAYS HB_METRICS_RETENTION_DAYS; do
    [[ "${!d}" =~ ^[0-9]+$ ]] && ((${!d} < 1)) && _hb_bad "${d} must be at least 1"
  done
  _hb_match HB_METRICS_RETENTION_SIZE '^[1-9][0-9]*(MB|GB|TB)$' "must be a size such as 8GB or 500MB"
  _hb_match HB_OBS_TIMEZONE '^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$' "must be an IANA time zone such as UTC or Europe/Berlin"
  # Rendered into double-quoted YAML, so no quote, backslash or backtick.
  local u url_re='^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]"`\]*)?$'
  for u in ${HB_OBS_PROBE_URLS}; do
    [[ "${u}" =~ ${url_re} ]] || _hb_bad "HB_OBS_PROBE_URLS: '${u}' must be an http(s) URL"
  done
  # Alloy counts crash lines with this pattern, inside one of its strings.
  [[ "${HB_CRASH_PATTERN}" != *$'\n'* ]] || _hb_bad "HB_CRASH_PATTERN may not contain newlines"
  return 0
}

# Validates and stops with every problem listed.
hb_require_valid_config() {
  if ! hb_validate_config; then
    {
      printf '\n%serror:%s the configuration is not valid%s\n' "${HB_RED}" "${HB_RESET}" \
        "${HB_CONFIG_FILE:+ (${HB_CONFIG_FILE})}"
      printf '%s\n' "${HB_CONFIG_ERRORS[@]}" | hb_config_label | sed 's/^/    - /'
    } >&2
    exit 1
  fi
}
