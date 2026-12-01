#!/usr/bin/env bash
# ==============================================================================
# Refuse a job the host is in no state to run.
# ==============================================================================
# The runner calls this before every job (ACTIONS_RUNNER_HOOK_JOB_STARTED),
# outside the workflow, so a workflow edit cannot skip it.
#
# A refusal FAILS the job, on purpose. Deploys are gated on CI, so "the host
# was not safe to test on" must never be recorded as "the tests passed"; a
# skipped or neutral job would read as exactly that.
#
# But a refusal is only for a host that is actually unsafe. A deploy in flight
# and a health probe that blips both pass on their own within a minute or two,
# so the hook WAITS them out (bounded) rather than failing a run over a timing
# coincidence: two releases at once used to fail the second one here, because
# one's deploy held the lock while the other's CI started.
#
# Settings (environment; `hb runners up` sets them from heisenberg.json):
#   HB_GUARD_STATE              the production state directory (bind-mounted
#                               read-only at /host-state in the container)
#   HB_GUARD_REQUIRE_MOUNT      1 = refuse unless HB_GUARD_STATE is a mount point
#                               (default: 1 inside a container, 0 on a native runner)
#   HB_GUARD_MOUNTINFO          the mount table read for that (/proc/self/mountinfo)
#   HB_GUARD_MIN_FREE_GB        refuse below this much free disk (default 25)
#   HB_GUARD_LOCK_WAIT_SECONDS  how long to wait for a deploy's lock (900)
#   HB_GUARD_PROD_URL           production's readiness URL
#   HB_GUARD_HEALTH_ATTEMPTS    probes before production counts as unwell (4)
#   HB_GUARD_HEALTH_RETRY_SECONDS  seconds between them (10)
#   HB_GUARD_REQUIRE_PROD       1 = refuse while production is unwell (1)
#   HB_GUARD_REQUIRE_DOCKER     1 = refuse while Docker does not answer (1)
# ==============================================================================
set -uo pipefail

# The runner invokes hooks as `bash -e <hook>`. Under -e any command that
# returns non-zero ends the script -- including a grep that simply found
# nothing, which is a normal answer here. That once aborted this hook with no
# reason given, and the job read as a refusal nobody could explain. Every check
# below decides for itself and calls refuse() deliberately.
set +e

STATE="${HB_GUARD_STATE:-/host-state}"
MIN_FREE_GB="${HB_GUARD_MIN_FREE_GB:-25}"
# A deploy is health + warm-up + smoke + soak: a few minutes. Fifteen covers a
# cold build too; past that the lock is stuck or stale, and the job is refused
# with the holder's pid so someone can tell which.
LOCK_WAIT_SECONDS="${HB_GUARD_LOCK_WAIT_SECONDS:-900}"
PROD_URL="${HB_GUARD_PROD_URL:-}"
HEALTH_ATTEMPTS="${HB_GUARD_HEALTH_ATTEMPTS:-4}"
HEALTH_RETRY_SECONDS="${HB_GUARD_HEALTH_RETRY_SECONDS:-10}"
REQUIRE_PROD="${HB_GUARD_REQUIRE_PROD:-1}"
REQUIRE_DOCKER="${HB_GUARD_REQUIRE_DOCKER:-1}"
MOUNTINFO="${HB_GUARD_MOUNTINFO:-/proc/self/mountinfo}"
# Inside a container the state directory must be the host's, bind-mounted;
# on a native runner it is the host's own directory and need not be a mount.
# /.dockerenv marks a Docker container; `hb runners up` also says so outright.
if [[ -n "${HB_GUARD_REQUIRE_MOUNT:-}" ]]; then
  REQUIRE_MOUNT="${HB_GUARD_REQUIRE_MOUNT}"
elif [[ -f /.dockerenv ]]; then
  REQUIRE_MOUNT=1
else
  REQUIRE_MOUNT=0
fi

# On stdout as a GitHub annotation, so the reason shows on the job's page.
refuse() { echo "::error::host guard: $*"; exit 1; }
note() { echo "    $*"; }

for n in MIN_FREE_GB LOCK_WAIT_SECONDS HEALTH_ATTEMPTS HEALTH_RETRY_SECONDS; do
  [[ "${!n}" =~ ^[0-9]+$ ]] || refuse "HB_GUARD_${n} is '${!n}', which is not a whole number"
done

echo "==> host guard"

# Whether a directory is a mount point: its own line in the mount table
# (mountinfo's fifth field, with spaces escaped as \040), or, with no table to
# read, util-linux's mountpoint. 2 = cannot tell.
is_mount() {
  local dir="${1%/}" esc
  [[ -n "${dir}" ]] || dir=/
  if [[ -r "${MOUNTINFO}" ]]; then
    esc="${dir// /\\040}"
    # Through the environment: awk -v would turn \040 back into a space.
    HB_MOUNT_DIR="${esc}" awk '$5 == ENVIRON["HB_MOUNT_DIR"] { found = 1 } END { exit !found }' "${MOUNTINFO}"
    return
  fi
  command -v mountpoint >/dev/null 2>&1 || return 2
  mountpoint -q "${dir}"
}

# --- 1. Disk ------------------------------------------------------------------
# A build that fills the disk takes production down with it. The state
# directory is a bind mount, so df on it reports the host's own filesystem
# rather than this container's overlay.
[[ -d "${STATE}" ]] || refuse "${STATE} does not exist, so the host's free space cannot be checked. Start runners with 'hb runners up'."
# A container started without the mount would see an empty directory of its
# own, and measure its overlay: plenty of room while the host is full. The
# native macOS runner reads the host's disk directly and skips this.
if [[ "${REQUIRE_MOUNT}" == "1" ]]; then
  is_mount "${STATE}"
  case $? in
    0) ;;
    2) refuse "cannot tell whether ${STATE} is a mount (no ${MOUNTINFO}, no mountpoint), so the host's free space cannot be trusted." ;;
    *) refuse "${STATE} exists but is not a mount, so it would measure this container's disk, not the host's. Start runners with 'hb runners up'." ;;
  esac
fi
free_kb="$(df -Pk "${STATE}" 2>/dev/null | awk 'NR==2 {print $4}')"
[[ "${free_kb}" =~ ^[0-9]+$ ]] || refuse "could not read the free space of ${STATE}"
free_gb=$((free_kb / 1024 / 1024))
note "host free space: ${free_gb} GiB (floor ${MIN_FREE_GB} GiB)"
((free_gb >= MIN_FREE_GB)) || refuse "only ${free_gb} GiB free on the host; need ${MIN_FREE_GB}. Free space (docker builder prune, old images), then re-run the job."

# --- 2. No production deploy in flight -----------------------------------------
# hb deploy holds this mkdir lock. Building images and booting containers
# underneath a deploy competes for the same daemon and disk, so wait for it to
# finish -- which it usually does within minutes -- rather than refusing.
lock="${STATE}/deploy.lock"
if [[ -d "${lock}" ]]; then
  note "a production deploy holds ${lock}; waiting for it (up to ${LOCK_WAIT_SECONDS}s)"
  waited=0
  while [[ -d "${lock}" ]] && ((waited < LOCK_WAIT_SECONDS)); do
    sleep 5
    waited=$((waited + 5))
  done
  if [[ -d "${lock}" ]]; then
    holder="$(cat "${lock}/pid" 2>/dev/null || echo unknown)"
    refuse "a production deploy has held ${lock} for over ${LOCK_WAIT_SECONDS}s (pid ${holder}). 'hb status' on the host shows whether a deploy is really running; if none is, the lock is stale and the next deploy takes it over."
  fi
  note "the deploy finished after ~${waited}s; carrying on"
fi

# --- 3. Production must be healthy --------------------------------------------
# If production is already unwell, adding a build and a boot is the wrong move,
# and a red CI run would bury the real problem. One missed probe is not
# "unwell" -- a release's own cutover or a busy second can miss a 5s window --
# so it takes several, spaced out.
if [[ "${REQUIRE_PROD}" == "1" ]]; then
  [[ -n "${PROD_URL}" ]] || refuse "HB_GUARD_PROD_URL is not set, so production's health cannot be checked"
  healthy=0
  for ((i = 1; i <= HEALTH_ATTEMPTS; i++)); do
    if curl -fsS --max-time 5 -o /dev/null "${PROD_URL}" 2>/dev/null; then healthy=1; break; fi
    if ((i < HEALTH_ATTEMPTS)); then
      note "production did not answer ready (probe ${i}/${HEALTH_ATTEMPTS}); retrying in ${HEALTH_RETRY_SECONDS}s"
      sleep "${HEALTH_RETRY_SECONDS}"
    fi
  done
  ((healthy)) || refuse "production is not reporting ready at ${PROD_URL} (${HEALTH_ATTEMPTS} probes). Fix production first; CI can wait."
  note "production: ready"
else
  note "production health: not required for this runner"
fi

# --- 4. Docker must answer ---------------------------------------------------------
if [[ "${REQUIRE_DOCKER}" == "1" ]]; then
  docker info >/dev/null 2>&1 || refuse "the Docker daemon is not answering through the mounted socket."
  note "docker: answering"
else
  note "docker: not required for this runner"
fi

echo "    host guard passed"
