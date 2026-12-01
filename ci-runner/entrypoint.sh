#!/usr/bin/env bash
# ==============================================================================
# Registers with GitHub on start and unregisters on stop.
# ==============================================================================
# The registration token is minted by `hb runners up` just before the container
# starts, arrives as RUNNER_TOKEN, and lasts an hour. It is used once, here,
# and then dropped from the environment the runner (and so every job) inherits:
# a job that could read it could register runners of its own on the
# repository for the rest of that hour.
# ==============================================================================
set -euo pipefail

: "${RUNNER_URL:?RUNNER_URL is required}"
: "${RUNNER_TOKEN:?RUNNER_TOKEN is required}"
: "${RUNNER_NAME:?RUNNER_NAME is required}"
RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,linux}"

token="${RUNNER_TOKEN}"
unset RUNNER_TOKEN

# The runner refuses to run as root, and the mounted host socket is owned by a
# group that does not exist in this image. Give `runner` access by GID rather
# than widening the socket's permissions on the host.
if [[ -S /var/run/docker.sock ]]; then
  sock_gid="$(stat -c '%g' /var/run/docker.sock)"
  if ! getent group "${sock_gid}" >/dev/null; then
    groupadd -g "${sock_gid}" hostdocker
  fi
  usermod -aG "$(getent group "${sock_gid}" | cut -d: -f1)" runner
fi

# Named volumes are created root-owned on first mount, and the unprivileged
# runner then cannot write its tool cache ("Access to the path
# '/home/runner/_work/_tool' is denied", every job, three seconds in). The
# cache volume is chowned only at its top: it can hold tens of thousands of
# files once warm, and a recursive chown on every start is minutes of nothing.
mkdir -p /home/runner/_work /home/runner/.cache
chown -R runner:runner /home/runner/_work
chown runner:runner /home/runner/.cache

cd /home/runner/actions-runner

# Best effort: the token may have expired by the time the runner stops (it
# lasts an hour). `hb runners down` also deletes registrations GitHub still
# lists as offline, so a missed removal does not linger.
unregister() {
  echo "==> removing the runner registration"
  sudo -u runner ./config.sh remove --token "${token}" || true
  exit 0
}
trap unregister SIGINT SIGTERM

sudo -u runner ./config.sh \
  --unattended \
  --replace \
  --url "${RUNNER_URL}" \
  --token "${token}" \
  --name "${RUNNER_NAME}" \
  --labels "${RUNNER_LABELS}" \
  --work /home/runner/_work

# sudo resets the environment, which is what keeps the token out of jobs; the
# hooks' settings and the job labelling contract are passed through by name.
sudo -u runner \
  --preserve-env=ACTIONS_RUNNER_HOOK_JOB_STARTED,ACTIONS_RUNNER_HOOK_JOB_COMPLETED,RUNNER_NAME,HB_JOB_LABEL,HB_JOB_OWNER_LABEL,HB_GUARD_STATE,HB_GUARD_REQUIRE_MOUNT,HB_GUARD_MIN_FREE_GB,HB_GUARD_PROD_URL,HB_GUARD_LOCK_WAIT_SECONDS,HB_GUARD_REQUIRE_PROD,HB_GUARD_REQUIRE_DOCKER,HB_GUARD_REAP,HB_GUARD_BUILD_CACHE,HB_GUARD_IMAGE_NAME,HB_GUARD_IMAGE_KEEP,XDG_CACHE_HOME \
  ./run.sh &
wait $!
