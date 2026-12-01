# CI runners on demand: GitHub Actions self-hosted runners on this machine.
# shellcheck shell=bash
#
# Production is the steady state on this machine; CI is a visitor. Runners are
# started only while GitHub has a run queued or in progress for HB_GITHUB_REPO
# and stopped HB_RUNNERS_IDLE_MINUTES after the last one finished, by
# hb_runners_autoscale, which hb watch calls every poll. Nobody has to remember
# to start or stop them, and two runs at once share them rather than one
# stopping them under the other.
#
# Linux jobs run in HB_RUNNERS_COUNT capped containers, on macOS (Docker
# Desktop) and on Linux alike; an optional native macOS runner, on a Mac only,
# takes jobs that need macOS itself. Both run the guard hooks in
# ci-runner/hooks before and after every job (see ci-runner/README.md).
#
# Nothing here registers a runner without a fresh registration token, minted
# through gh at start time. It is handed to the container as an environment
# variable and never written to a file by hb.

hb_use state github

HB_RUNNER_SOURCES="${HB_HOME}/ci-runner"
# Internal names, derived from the app so two apps on one machine never collide.
HB_RUNNER_IMAGE="hb-${HB_APP_NAME}-runner:latest"
HB_RUNNER_CONTAINER="hb-${HB_APP_NAME}-runner"   # runner i is ...-runner-i
HB_RUNNER_NETWORK="hb-${HB_APP_NAME}-ci"
HB_RUNNER_IDLE_FILE="${HB_STATE}/runners-idle-since"
# Stamped on the runner image at build time (see hb_runners_image_stale). It is
# NOT a reaping marker: nothing ever selects images by label for removal.
HB_RUNNER_SOURCES_LABEL="${HB_LABEL_PREFIX}.runner-sources"
# The two markers a job puts on what it starts, so the job-completed hook can
# remove exactly that and nothing else. Never put them on an image: containers
# inherit image labels, and production containers would then carry them.
HB_JOB_LABEL="${HB_LABEL_PREFIX}.ci-job=true"
hb_runners_owner_label() { echo "${HB_LABEL_PREFIX}.ci-runner=$1"; }

hb_runners_container() { echo "${HB_RUNNER_CONTAINER}-$1"; }
hb_runners_name()      { echo "${HB_RUNNERS_NAME}-$1"; }
hb_runners_macos_name(){ echo "${HB_RUNNERS_NAME}-native"; }

_hb_runners_docker() { "${HB_DOCKER_BIN}" "$@"; }

# Names of the Linux runner containers that are up, one per line.
hb_runners_running() {
  _hb_runners_docker ps --format '{{.Names}}' 2>/dev/null | grep -E "^${HB_RUNNER_CONTAINER}-[0-9]+$" || true
}

hb_runners_running_count() { hb_runners_running | grep -c . || true; }

# --- The image ----------------------------------------------------------------------
# The newest mtime among the image's sources, as an integer, so "is the image
# stale" needs no date parsing and behaves the same on BSD and GNU.
hb_runners_sources_mtime() {
  local newest=0 m f
  while IFS= read -r f; do
    m="$(stat -c %Y "${f}" 2>/dev/null || stat -f %m "${f}" 2>/dev/null || echo 0)"
    ((m > newest)) && newest="${m}"
  done < <(find "${HB_RUNNER_SOURCES}" -type f)
  echo "${newest}"
}

# True when the image is missing or predates the Dockerfile, the entrypoint or
# a guard hook. Building only when the image was MISSING once meant that
# editing a hook and starting the runners ran the OLD hook, silently. The hooks
# are the host's protection; running a stale copy of them quietly is the one
# thing this must not do. An image without the stamp counts as stale.
hb_runners_image_stale() {
  local stamped
  stamped="$(_hb_runners_docker image inspect -f "{{ index .Config.Labels \"${HB_RUNNER_SOURCES_LABEL}\" }}" \
             "${HB_RUNNER_IMAGE}" 2>/dev/null || true)"
  [[ "${stamped}" =~ ^[0-9]+$ ]] || return 0
  (($(hb_runners_sources_mtime) > stamped))
}

hb_runners_build() {
  hb_step "Building ${HB_RUNNER_IMAGE}"
  # Explicit failure handling throughout this file: autoscale runs these in a
  # subshell under `if !`, where bash ignores set -e, so a failed step would
  # otherwise carry on regardless (and start runners on no image at all).
  # Both checksums: the image is built for the daemon's own architecture
  # (arm64 on a Mac or an ARM server, x64 on most Linux machines) and the
  # Dockerfile takes the one that matches what it downloads.
  if ! _hb_runners_docker build --pull \
      --label "${HB_RUNNER_SOURCES_LABEL}=$(hb_runners_sources_mtime)" \
      --build-arg "RUNNER_VERSION=${HB_RUNNERS_VERSION}" \
      --build-arg "RUNNER_SHA256_ARM64=${HB_RUNNERS_SHA256_LINUX}" \
      --build-arg "RUNNER_SHA256_X64=${HB_RUNNERS_SHA256_LINUX_X64}" \
      --build-arg "EXTRA_PACKAGES=${HB_RUNNERS_PACKAGES}" \
      -t "${HB_RUNNER_IMAGE}" "${HB_RUNNER_SOURCES}" 2>&1 | hb_indent; then
    hb_fail "the runner image did not build"
  fi
  hb_info "built"
}

# --- GitHub -------------------------------------------------------------------------
# A registration token lasts an hour; one serves every runner started together.
hb_runners_token() {
  local token
  token="$(hb_gh_retry api -X POST "repos/${HB_GITHUB_REPO}/actions/runners/registration-token" --jq '.token')" || token=""
  [[ -n "${token}" && "${token}" != "null" ]] || \
    hb_fail "could not mint a runner registration token for ${HB_GITHUB_REPO} (gh must be signed in as an admin of the repository)"
  printf '%s' "${token}"
}

# How many runs GitHub has queued or in progress, or "" when it cannot be asked.
#
# Read from the newest runs, unfiltered: the API's own ?status=queued filter
# lags. It once answered 0 for a run the same API listed as queued a second
# later, and a fresh push waited for runners that were never started.
hb_runners_active_runs() {
  local n
  n="$(hb_gh_retry api "repos/${HB_GITHUB_REPO}/actions/runs?per_page=50" \
       --jq '[.workflow_runs[] | select(.status != "completed")] | length')" || n=""
  [[ "${n}" =~ ^[0-9]+$ ]] && printf '%s' "${n}"
  return 0
}

# Whether GitHub says one of OUR runners is in the middle of a job. When it
# cannot say, assume busy: stopping a runner mid-job fails someone's run.
hb_runners_busy() {
  local n
  n="$(hb_gh_retry api "repos/${HB_GITHUB_REPO}/actions/runners?per_page=100" \
       --jq "[.runners[] | select(.busy and (.name | startswith(\"${HB_RUNNERS_NAME}-\")))] | length")" || return 0
  [[ "${n}" =~ ^[0-9]+$ ]] || return 0
  ((n > 0))
}

# Deletes the registrations of Linux runners GitHub still lists as offline. The
# entrypoint unregisters on stop, but only while its token is valid (an hour);
# a runner up longer than that leaves a dead entry behind. The native macOS
# runner is registered once, at install, so its entry is never touched here.
hb_runners_forget_offline() {
  local lines id name
  lines="$(hb_gh_retry api "repos/${HB_GITHUB_REPO}/actions/runners?per_page=100" \
           --jq '.runners[] | select(.status == "offline") | "\(.id) \(.name)"')" || return 0
  while read -r id name; do
    [[ "${id}" =~ ^[0-9]+$ && "${name}" == "${HB_RUNNERS_NAME}-"* ]] || continue
    [[ "${name#"${HB_RUNNERS_NAME}-"}" =~ ^[0-9]+$ ]] || continue
    if hb_gh_retry api -X DELETE "repos/${HB_GITHUB_REPO}/actions/runners/${id}" >/dev/null; then
      hb_info "removed the stale registration ${name}"
    fi
  done <<<"${lines}"
}

# --- Starting and stopping ---------------------------------------------------------
# Production's readiness, as a runner container reaches it: the admin port is
# published on the host's loopback, which Docker Desktop (macOS and Linux)
# exposes to containers as host.docker.internal. Docker Engine does not: there
# --add-host host-gateway (below) names the host's bridge address, which reaches
# a port published on 127.0.0.1 only if the gateway also listens there (see
# docs/linux.md).
hb_runners_prod_url() { echo "http://host.docker.internal:${HB_ADMIN_PORT}${HB_READY_PATH}"; }

_hb_runners_start_one() {   # i token
  local i="$1" token="$2" container name
  container="$(hb_runners_container "${i}")"
  name="$(hb_runners_name "${i}")"
  _hb_runners_docker rm -f "${container}" >/dev/null 2>&1 || true

  hb_step "Registering and starting ${name}"
  hb_info "labels: ${HB_RUNNERS_LABELS}"
  hb_info "caps:   ${HB_RUNNERS_MEMORY} memory (no swap beyond it), ${HB_RUNNERS_CPUS} CPUs"

  # --restart no: a runner that came back on its own after a reboot would
  # re-register with an expired token, and runners are never meant to outlive
  # the run they were started for anyway; autoscale starts them again.
  #
  # The production state directory is mounted read-only: the guards read the
  # deploy lock and the disk through it, and the cleanup reads which image tags
  # production needs. Nothing in a job can write production's state. The guard
  # is told it must be a mount (HB_GUARD_REQUIRE_MOUNT), so a container started
  # without it refuses jobs instead of measuring its own overlay disk.
  #
  # /var/run/docker.sock is the daemon's own path on every platform: Docker
  # Desktop maps it to its VM's socket, Docker Engine has it there.
  #
  # The token is passed in the environment, used once by the entrypoint and
  # dropped from what the runner and its jobs inherit.
  _hb_runners_docker run -d \
    --name "${container}" \
    --restart no \
    --label "${HB_LABEL_PREFIX}.app=${HB_APP_NAME}" \
    --label "${HB_LABEL_PREFIX}.role=ci-runner" \
    --memory "${HB_RUNNERS_MEMORY}" --memory-swap "${HB_RUNNERS_MEMORY}" \
    --cpus "${HB_RUNNERS_CPUS}" \
    --security-opt no-new-privileges \
    --network "${HB_RUNNER_NETWORK}" \
    --add-host host.docker.internal:host-gateway \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${HB_STATE}:/host-state:ro" \
    -v "${HB_RUNNER_CONTAINER}-work-${i}:/home/runner/_work" \
    -v "${HB_RUNNER_CONTAINER}-cache:/home/runner/.cache" \
    -e "RUNNER_URL=https://github.com/${HB_GITHUB_REPO}" \
    -e "RUNNER_TOKEN=${token}" \
    -e "RUNNER_NAME=${name}" \
    -e "RUNNER_LABELS=${HB_RUNNERS_LABELS}" \
    -e "XDG_CACHE_HOME=/home/runner/.cache" \
    -e "HB_JOB_LABEL=${HB_JOB_LABEL}" \
    -e "HB_JOB_OWNER_LABEL=$(hb_runners_owner_label "${name}")" \
    -e "HB_GUARD_STATE=/host-state" \
    -e "HB_GUARD_REQUIRE_MOUNT=1" \
    -e "HB_GUARD_MIN_FREE_GB=${HB_RUNNERS_MIN_FREE_GB}" \
    -e "HB_GUARD_LOCK_WAIT_SECONDS=${HB_RUNNERS_LOCK_WAIT_SECONDS}" \
    -e "HB_GUARD_PROD_URL=$(hb_runners_prod_url)" \
    -e "HB_GUARD_REQUIRE_PROD=1" \
    -e "HB_GUARD_REQUIRE_DOCKER=1" \
    -e "HB_GUARD_REAP=1" \
    -e "HB_GUARD_BUILD_CACHE=${HB_RUNNERS_BUILD_CACHE}" \
    -e "HB_GUARD_IMAGE_NAME=${HB_IMAGE_NAME}" \
    -e "HB_GUARD_IMAGE_KEEP=${HB_IMAGE_KEEP}" \
    "${HB_RUNNER_IMAGE}" >/dev/null || hb_fail "could not start ${container}"
  hb_info "started; 'hb runners logs ${i}' to watch it come up"
}

# Starts every Linux runner that is not up (and builds a missing or stale image
# first). Fails with hb_fail; autoscale calls it in a subshell.
hb_runners_up() {
  hb_require_bin "${HB_DOCKER_BIN}"
  hb_require_bin "${HB_GH_BIN}" "It mints the runners' registration tokens: brew install gh, then gh auth login."
  _hb_runners_docker info >/dev/null 2>&1 || hb_fail "Docker is not running"

  if hb_runners_image_stale; then
    hb_info "the runner image is missing or older than its sources; building it first"
    hb_runners_build
  fi

  # The guards read the disk and the deploy lock through this mount, and refuse
  # every job when it is missing; make sure it exists before anything mounts it.
  mkdir -p "${HB_STATE}"

  _hb_runners_docker network inspect "${HB_RUNNER_NETWORK}" >/dev/null 2>&1 || \
    _hb_runners_docker network create \
      --label "${HB_LABEL_PREFIX}.app=${HB_APP_NAME}" --label "${HB_LABEL_PREFIX}.role=ci-runner" \
      "${HB_RUNNER_NETWORK}" >/dev/null || hb_fail "could not create the network ${HB_RUNNER_NETWORK}"

  local i token="" running
  running="$(hb_runners_running)"
  for ((i = 1; i <= HB_RUNNERS_COUNT; i++)); do
    if grep -qx "$(hb_runners_container "${i}")" <<<"${running}"; then
      hb_info "$(hb_runners_name "${i}") is already running"
      continue
    fi
    # hb_fail inside $( ) ends only the substitution; pass the failure on.
    [[ -n "${token}" ]] || token="$(hb_runners_token)" || exit 1
    _hb_runners_start_one "${i}" "${token}"
  done
}

# Stops every Linux runner container of this app, up or not. SIGTERM reaches
# the entrypoint, which unregisters before exiting; in parallel, because each
# may take its full 30-second grace.
hb_runners_stop_containers() {
  local containers c
  containers="$(_hb_runners_docker ps -a --format '{{.Names}}' 2>/dev/null \
                | grep -E "^${HB_RUNNER_CONTAINER}-[0-9]+$" || true)"
  [[ -n "${containers}" ]] || return 0
  for c in ${containers}; do _hb_runners_docker stop -t 30 "${c}" >/dev/null 2>&1 & done
  wait
  for c in ${containers}; do _hb_runners_docker rm -f "${c}" >/dev/null 2>&1 || true; done
  hb_info "stopped $(echo "${containers}" | tr '\n' ' ')"
}

hb_runners_down() {
  hb_runners_stop_containers
  hb_runners_macos_installed && hb_runners_macos_running && { hb_runners_macos stop || true; }
  rm -f "${HB_RUNNER_IDLE_FILE}"
  hb_have "${HB_GH_BIN}" && [[ -n "${HB_GITHUB_REPO}" ]] && hb_runners_forget_offline
  return 0
}

# --- The native macOS runner -----------------------------------------------------------
# Native, not a container, because the jobs it exists for need macOS itself.
# That means no cgroup caps, so the guard hooks do the protecting: the same
# scripts, pointed at host paths. It is installed once (registered, and run by
# launchd through the runner's own svc.sh) and then started and stopped by
# autoscale with the Linux runners.

# Never true on Linux, whatever is on disk: autoscale and down then leave the
# native runner's code paths alone there.
hb_runners_macos_installed() { hb_is_macos && [[ -f "${HB_RUNNERS_MACOS_DIR}/.runner" ]]; }

hb_runners_macos_running() {
  pgrep -f "${HB_RUNNERS_MACOS_DIR}/bin/Runner.Listener" >/dev/null 2>&1
}

# The runner reads .env on start. It is rewritten on EVERY start, not only at
# install: a copy written once at install kept an old runner on settings that
# had since changed, and it reaped another runner's containers as a result.
_hb_runners_macos_env() {
  local name; name="$(hb_runners_macos_name)"
  cat >"${HB_RUNNERS_MACOS_DIR}/.env" <<ENV
ACTIONS_RUNNER_HOOK_JOB_STARTED=${HB_RUNNER_SOURCES}/hooks/job-started.sh
ACTIONS_RUNNER_HOOK_JOB_COMPLETED=${HB_RUNNER_SOURCES}/hooks/job-completed.sh
HB_JOB_LABEL=${HB_JOB_LABEL}
HB_JOB_OWNER_LABEL=$(hb_runners_owner_label "${name}")
HB_GUARD_STATE=${HB_STATE}
HB_GUARD_REQUIRE_MOUNT=0
HB_GUARD_MIN_FREE_GB=${HB_RUNNERS_MIN_FREE_GB}
HB_GUARD_LOCK_WAIT_SECONDS=${HB_RUNNERS_LOCK_WAIT_SECONDS}
HB_GUARD_PROD_URL=http://127.0.0.1:${HB_ADMIN_PORT}${HB_READY_PATH}
HB_GUARD_REQUIRE_PROD=1
HB_GUARD_REQUIRE_DOCKER=0
HB_GUARD_REAP=0
HB_GUARD_BUILD_CACHE=${HB_RUNNERS_BUILD_CACHE}
ENV
}

_hb_runners_svc() { (cd "${HB_RUNNERS_MACOS_DIR}" && ./svc.sh "$@"); }

# The native runner is macOS only; on Linux every subcommand says so plainly
# rather than failing on a missing svc.sh or a launchd it cannot find.
hb_runners_require_macos() {
  hb_is_macos || hb_fail "the native macOS runner needs macOS; this is $(hb_os_name), where the Linux runners (hb runners up) take every job"
}

hb_runners_macos() {   # start | stop | status
  hb_runners_require_macos
  hb_runners_macos_installed || hb_fail "no macOS runner at ${HB_RUNNERS_MACOS_DIR}; run: hb runners macos install"
  case "$1" in
    start)  _hb_runners_macos_env; _hb_runners_svc start ;;
    stop)   _hb_runners_svc stop ;;
    status) _hb_runners_svc status ;;
  esac
}

hb_runners_macos_install() {
  hb_runners_require_macos
  if hb_runners_macos_installed; then
    hb_info "already installed at ${HB_RUNNERS_MACOS_DIR}"
    return 0
  fi
  local dir="${HB_RUNNERS_MACOS_DIR}" tarball name
  name="$(hb_runners_macos_name)"
  tarball="${dir}/runner.tar.gz"
  mkdir -p "${dir}"

  hb_step "Fetching GitHub's runner ${HB_RUNNERS_VERSION}"
  curl -fsSL -o "${tarball}" \
    "https://github.com/actions/runner/releases/download/v${HB_RUNNERS_VERSION}/actions-runner-osx-arm64-${HB_RUNNERS_VERSION}.tar.gz" \
    || hb_fail "download failed"
  if [[ "$(hb_sha256 "${tarball}")" != "${HB_RUNNERS_SHA256_MACOS}" ]]; then
    rm -f "${tarball}"
    hb_fail "checksum mismatch on the runner tarball; not unpacking it (HB_RUNNERS_SHA256_MACOS)"
  fi
  hb_info "checksum verified"
  tar xzf "${tarball}" -C "${dir}"
  rm -f "${tarball}"

  hb_step "Registering ${name}"
  (cd "${dir}" && ./config.sh --unattended --replace \
      --url "https://github.com/${HB_GITHUB_REPO}" \
      --token "$(hb_runners_token)" \
      --name "${name}" \
      --labels "${HB_RUNNERS_MACOS_LABELS}" \
      --work "${dir}/_work") 2>&1 | hb_indent
  hb_runners_macos_installed || hb_fail "registration failed"
  _hb_runners_macos_env

  # svc.sh installs a launchd agent that starts at login. It is stopped here
  # straight away: autoscale starts it when a run needs it, and after a reboot
  # stops it again once idle, like the Linux runners.
  hb_step "Installing its launchd service (stopped until a run needs it)"
  _hb_runners_svc install 2>&1 | hb_indent
  _hb_runners_svc stop >/dev/null 2>&1 || true
  hb_info "installed"
}

hb_runners_macos_uninstall() {
  hb_runners_require_macos
  hb_runners_macos_installed || { hb_info "no macOS runner at ${HB_RUNNERS_MACOS_DIR}"; return 0; }
  hb_step "Removing $(hb_runners_macos_name)"
  _hb_runners_svc stop >/dev/null 2>&1 || true
  _hb_runners_svc uninstall 2>&1 | hb_indent || true
  # A removal needs a token too; a registration token is accepted for it.
  (cd "${HB_RUNNERS_MACOS_DIR}" && ./config.sh remove --token "$(hb_runners_token)") 2>&1 | hb_indent || true
  hb_info "removed; ${HB_RUNNERS_MACOS_DIR} left in place"
}

# --- On demand -------------------------------------------------------------------------
# One decision per call; hb watch makes it every poll:
#   a run queued or in progress, and runners missing -> start them
#   nothing queued or running -> mark idle; once idle for HB_RUNNERS_IDLE_MINUTES
#     and no runner of ours mid-job according to GitHub -> stop them all
#   GitHub not answering -> change nothing
#   HB_RUNNERS=off -> stop any that are up (turning the module off puts them away)
hb_runners_autoscale() {
  local up mac_up=0 active out
  up="$(hb_runners_running_count)"
  if hb_runners_macos_installed && hb_runners_macos_running; then mac_up=1; fi

  if [[ "${HB_RUNNERS}" != "on" ]]; then
    if ((up > 0 || mac_up)); then
      echo "runners: HB_RUNNERS is off; stopping the runners that are up"
      (hb_runners_down) >/dev/null 2>&1 || true
    fi
    return 0
  fi

  active="$(hb_runners_active_runs)"
  if [[ -z "${active}" ]]; then
    echo "runners: GitHub did not answer; leaving ${up} runner(s) as they are"
    return 0
  fi

  if ((active > 0)); then
    rm -f "${HB_RUNNER_IDLE_FILE}"
    if ((up < HB_RUNNERS_COUNT)); then
      echo "runners: ${active} run(s) queued or in progress and ${up}/${HB_RUNNERS_COUNT} runners up; starting them"
      # A subshell, because hb_fail exits: a runner that will not start must
      # not take the rest of the watcher's poll down with it.
      if ! out="$( (hb_runners_up) 2>&1)"; then
        echo "runners: the Linux runners would not start: $(printf '%s\n' "${out}" | grep -v '^[[:space:]]*$' | tail -1)"
        return 1
      fi
    fi
    if [[ "${HB_RUNNERS_MACOS}" == "on" ]] && ((mac_up == 0)); then
      if ! hb_runners_macos_installed; then
        echo "runners: HB_RUNNERS_MACOS=on but no macOS runner is installed (hb runners macos install)"
      elif ! (hb_runners_macos start) >/dev/null 2>&1; then
        echo "runners: the macOS runner would not start; its jobs will wait"
      fi
    fi
    return 0
  fi

  if ((up == 0 && mac_up == 0)); then
    rm -f "${HB_RUNNER_IDLE_FILE}"
    return 0
  fi
  # Not the moment a run ends: the next run of a push often queues seconds
  # later, and a runner stopped under it costs a minute of registering again.
  if [[ ! -f "${HB_RUNNER_IDLE_FILE}" ]]; then
    mkdir -p "${HB_STATE}"
    date +%s >"${HB_RUNNER_IDLE_FILE}"
    echo "runners: idle; stopping them in ${HB_RUNNERS_IDLE_MINUTES}m unless a run arrives"
    return 0
  fi
  local since idle
  since="$(cat "${HB_RUNNER_IDLE_FILE}" 2>/dev/null || true)"
  [[ "${since}" =~ ^[0-9]+$ ]] || since="$(date +%s)"
  idle=$(($(date +%s) - since))
  ((idle >= HB_RUNNERS_IDLE_MINUTES * 60)) || return 0
  if hb_runners_busy; then
    echo "runners: idle for $((idle / 60))m but GitHub says one is mid-job; leaving them up"
    return 0
  fi
  echo "runners: idle for $((idle / 60))m; stopping them"
  (hb_runners_down) >/dev/null 2>&1 || true
}
