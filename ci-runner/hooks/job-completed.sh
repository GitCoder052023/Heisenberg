#!/usr/bin/env bash
# ==============================================================================
# Give the host back after every job.
# ==============================================================================
# The runner calls this after every job (ACTIONS_RUNNER_HOOK_JOB_COMPLETED),
# whether it passed, failed or was cancelled. Without it a cancelled job's
# containers keep running and the build cache grows run after run until the
# machine has no room left for production.
#
# The cost of a wrong match here is production, so removal is deliberately
# narrow and every rule below comes from something that went wrong:
#
#  * Containers and networks are found by OWNER, never by name prefix. Several
#    runners run jobs side by side on one daemon, and a prefix matches the
#    other runner's job (and once matched the runner's own container).
#  * A container is removed only when it carries BOTH markers -- the job label
#    and this runner's owner label -- set on the container itself. An owner
#    label once sat on a CI-built IMAGE; containers inherit image labels, the
#    production API started from that image carried it, and the reaper deleted
#    the live API. So a label that came from the image does not count, and
#    images are never labelled for reaping.
#  * Nothing that belongs to a compose project is ever removed, whatever its
#    labels say: production and the observability stack are compose projects.
#  * `docker system prune` is never used: it takes networks and volumes the
#    production stack depends on. Images are bounded by count, never by label,
#    and the tags production names in its state directory are never taken.
#
# Workflows label what they start with the two markers the runner exports:
#   docker run --label "$HB_JOB_LABEL" --label "$HB_JOB_OWNER_LABEL" ...
#   docker network create --label "$HB_JOB_LABEL" --label "$HB_JOB_OWNER_LABEL" ...
#
# Settings (environment; `hb runners up` sets them from heisenberg.json):
#   HB_JOB_LABEL, HB_JOB_OWNER_LABEL   the two markers, as key=value
#   HB_GUARD_STATE        production state directory (read-only)
#   HB_GUARD_REAP         1 = remove what this runner's job left behind. Default:
#                         1 in the Linux container, 0 on a native macOS runner
#   HB_GUARD_IMAGE_NAME   the app's image repository, bounded to
#   HB_GUARD_IMAGE_KEEP   this many tags (plus whatever production names)
#   HB_GUARD_BUILD_CACHE  the build cache is held to this size (default 8GB)
# ==============================================================================
set -uo pipefail
# See job-started.sh: under the runner's `bash -e`, a grep that finds nothing
# would end the cleanup halfway. Each step decides for itself.
set +e

STATE="${HB_GUARD_STATE:-/host-state}"
CACHE_BUDGET="${HB_GUARD_BUILD_CACHE:-8GB}"
IMAGE_NAME="${HB_GUARD_IMAGE_NAME:-}"
IMAGE_KEEP="${HB_GUARD_IMAGE_KEEP:-5}"
JOB_LABEL="${HB_JOB_LABEL:-}"
OWNER_LABEL="${HB_JOB_OWNER_LABEL:-}"
COMPOSE_LABEL="com.docker.compose.project"

# The platform decides the default and the environment can only opt in or out
# explicitly. A per-runner setting written once at install time once left an
# old native runner reaping containers the Linux runner's job was still using.
if [[ -n "${HB_GUARD_REAP:-}" ]]; then
  REAP="${HB_GUARD_REAP}"
elif [[ "$(uname -s)" == "Darwin" ]]; then
  REAP=0
else
  REAP=1
fi

# This runner's own container id (a container's hostname is its short id), so
# it never removes itself or cuts itself off a network it is detaching from.
SELF_ID="${HB_GUARD_SELF_ID:-$(cat /etc/hostname 2>/dev/null || true)}"

note() { echo "    $*"; }

free_gb() {
  local kb
  kb="$(df -Pk "${STATE}" 2>/dev/null | awk 'NR==2 {print $4}')"
  [[ "${kb}" =~ ^[0-9]+$ ]] && echo $((kb / 1024 / 1024)) || echo "?"
}

# One label of a container, network or image: kind id key.
label_of() {
  case "$1" in
    container) docker inspect -f "{{ index .Config.Labels \"$3\" }}" "$2" 2>/dev/null ;;
    network)   docker network inspect -f "{{ index .Labels \"$3\" }}" "$2" 2>/dev/null ;;
    image)     docker image inspect -f "{{ index .Config.Labels \"$3\" }}" "$2" 2>/dev/null ;;
  esac
}

# True when this container is this runner's job's own, by every rule above.
# The daemon's label filter already selected it; the checks are repeated here
# because "the filter was right" is not something to bet production on.
reapable_container() {
  local cid="$1" image
  [[ -n "${SELF_ID}" && ( "${cid}" == "${SELF_ID}"* || "${SELF_ID}" == "${cid}"* ) ]] && return 1
  [[ "$(label_of container "${cid}" "${JOB_KEY}")" == "${JOB_VALUE}" ]] || return 1
  [[ "$(label_of container "${cid}" "${OWNER_KEY}")" == "${OWNER_VALUE}" ]] || return 1
  if [[ -n "$(label_of container "${cid}" "${COMPOSE_LABEL}")" ]]; then
    note "leaving $(name_of "${cid}") alone: it belongs to compose project $(label_of container "${cid}" "${COMPOSE_LABEL}")"
    return 1
  fi
  image="$(docker inspect -f '{{.Image}}' "${cid}" 2>/dev/null)"
  if [[ -n "${image}" ]] && [[ -n "$(label_of image "${image}" "${JOB_KEY}")$(label_of image "${image}" "${OWNER_KEY}")" ]]; then
    note "leaving $(name_of "${cid}") alone: its markers come from its image, not from a job. Do not label images with HB_JOB_LABEL."
    return 1
  fi
  return 0
}

reapable_network() {
  local nid="$1"
  [[ "$(label_of network "${nid}" "${JOB_KEY}")" == "${JOB_VALUE}" ]] || return 1
  [[ "$(label_of network "${nid}" "${OWNER_KEY}")" == "${OWNER_VALUE}" ]] || return 1
  [[ -z "$(label_of network "${nid}" "${COMPOSE_LABEL}")" ]] || return 1
  return 0
}

name_of() { docker inspect -f '{{.Name}}' "$1" 2>/dev/null | sed 's#^/##'; }

before="$(free_gb)"
echo "==> host cleanup (free: ${before} GiB)"

# --- What this runner's job started -----------------------------------------------
if [[ "${REAP}" != "1" ]]; then
  note "containers and networks: not this runner's to remove"
elif [[ "${JOB_LABEL}" != *=?* || "${OWNER_LABEL}" != *=?* ]]; then
  # Without both markers there is no way to tell this job's containers from
  # anyone else's, so nothing is guessed at.
  note "containers and networks: HB_JOB_LABEL / HB_JOB_OWNER_LABEL not set; removing nothing"
else
  JOB_KEY="${JOB_LABEL%%=*}"; JOB_VALUE="${JOB_LABEL#*=}"
  OWNER_KEY="${OWNER_LABEL%%=*}"; OWNER_VALUE="${OWNER_LABEL#*=}"
  for cid in $(docker ps -aq --filter "label=${JOB_LABEL}" --filter "label=${OWNER_LABEL}" 2>/dev/null); do
    reapable_container "${cid}" || continue
    note "removing $(name_of "${cid}") (left by this runner's job)"
    docker rm -f -v "${cid}" >/dev/null 2>&1
  done
  for nid in $(docker network ls -q --filter "label=${JOB_LABEL}" --filter "label=${OWNER_LABEL}" 2>/dev/null); do
    reapable_network "${nid}" || continue
    # The runner may have joined the job's network to reach what it booted.
    [[ -n "${SELF_ID}" ]] && docker network disconnect -f "${nid}" "${SELF_ID}" >/dev/null 2>&1
    note "removing network ${nid}"
    docker network rm "${nid}" >/dev/null 2>&1
  done
fi

# --- Images ---------------------------------------------------------------------
# Untagged layers from this job's builds: nothing can be using a dangling image
# by name, so this is always safe.
docker image prune -f >/dev/null 2>&1

# The app's tagged images, which CI builds on this daemon so a deploy can ship
# the exact artifact it tested. Bounded rather than spared, or they pile up one
# per run. The newest IMAGE_KEEP survive, and every tag production names -- live,
# previous, last-good, either colour -- survives whatever its age, read from the
# read-only state mount so this cannot be wrong about what is live. Only a
# reaping runner does it: two runners pruning one daemon at once race over a
# rollback target.
if [[ "${REAP}" == "1" && -n "${IMAGE_NAME}" && "${IMAGE_KEEP}" =~ ^[1-9][0-9]*$ ]]; then
  protected="$(cat "${STATE}/current-tag" "${STATE}/previous-tag" "${STATE}/last-good-tag" \
                   "${STATE}/tag-blue" "${STATE}/tag-green" 2>/dev/null | tr -d ' \t' | grep -v '^$')"
  kept=0
  while IFS= read -r tag; do
    [[ -n "${tag}" && "${tag}" != "<none>" ]] || continue
    # A run's own scratch tag may belong to a job still running on the other
    # runner; the workflow that made it removes it.
    [[ "${tag}" == "ci" || "${tag}" == ci-* ]] && continue
    kept=$((kept + 1))
    ((kept <= IMAGE_KEEP)) && continue
    grep -qxF "${tag}" <<<"${protected}" && continue
    note "pruning ${IMAGE_NAME}:${tag} (beyond the newest ${IMAGE_KEEP})"
    docker image rm "${IMAGE_NAME}:${tag}" >/dev/null 2>&1
  done < <(docker images --format '{{.Tag}}' "${IMAGE_NAME}" 2>/dev/null)
fi

# Keep the build cache useful but bounded: the next run still gets its layers,
# it just cannot grow without end.
docker builder prune -f --keep-storage "${CACHE_BUDGET}" >/dev/null 2>&1

echo "    free: ${before} GiB -> $(free_gb) GiB (build cache held to ${CACHE_BUDGET})"
exit 0
