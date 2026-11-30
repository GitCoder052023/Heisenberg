# The deploy lock: one deploy or rollback at a time per app.
# shellcheck shell=bash

# mkdir is atomic, so it works as a mutex without flock (macOS has none).
# A lock whose holder is dead is stale and is taken over: a deploy killed by a
# reboot once left its lock forever and every later deploy refused to start.
HB_LOCK="${HB_STATE}/deploy.lock"

hb_lock_holder_alive() {
  local pid
  pid="$(cat "${HB_LOCK}/pid" 2>/dev/null || echo '')"
  # No pid yet: the holder is between its mkdir and writing the file. Alive.
  [[ -z "${pid}" ]] && return 0
  kill -0 "${pid}" 2>/dev/null
}

hb_acquire_lock() {
  local waited=0 wait_for="${HB_LOCK_WAIT_SECONDS:-0}"
  mkdir -p "${HB_STATE}"
  until mkdir "${HB_LOCK}" 2>/dev/null; do
    if ! hb_lock_holder_alive; then
      hb_warn "the deploy lock was held by pid $(cat "${HB_LOCK}/pid" 2>/dev/null), which is gone; taking it over"
      rm -rf "${HB_LOCK}"
      continue
    fi
    if ((waited >= wait_for)); then
      hb_fail "another deploy is running (pid $(cat "${HB_LOCK}/pid" 2>/dev/null || echo '?'))"
    fi
    ((waited == 0)) && hb_info "another deploy holds the lock; waiting up to ${wait_for}s"
    sleep 5
    waited=$((waited + 5))
  done
  echo "$$" >"${HB_LOCK}/pid"
}

hb_release_lock() { rm -rf "${HB_LOCK}"; }

hb_deploy_in_progress() { [[ -d "${HB_LOCK}" ]] && hb_lock_holder_alive; }
