#!/bin/sh
# ==============================================================================
# Heisenberg -- state-probe: disk space and deploy state as Prometheus metrics.
# ==============================================================================
# Runs inside the state-probe container (the node-exporter image's busybox),
# with no network. Every 30 seconds it writes /textfile/heisenberg.prom, which
# node-exporter serves.
#
# Disks are measured with df, not node_exporter's filesystem collector: through
# Docker Desktop's virtiofs the Mac's disk reports a block size 256x its
# fragment size, and the collector multiplies by the wrong one (it once read
# 23.9 TB free on a 494 GB disk). df gets it right, on Docker Engine too.
#
#   /textfile    a Docker volume, so it sits on Docker's disk: the VM's on
#                Docker Desktop, Docker's data root on Engine      -> disk="docker"
#   /hb-state    HB_STATE, read-only, on the host's own disk        -> disk="host"
#                and what hb deploy, rollback, pause and the watcher leave
#                behind. Only the state directory is mounted, never HB_ROOT,
#                which also holds the app's secrets.
# ==============================================================================
set -u

OUT=/textfile/heisenberg.prom
STATE=/hb-state

count() { ls -1 "$@" 2>/dev/null | wc -l | tr -d ' '; }
flag() { if [ -e "$1" ]; then echo 1; else echo 0; fi; }
mtime() { stat -c %Y "$1" 2>/dev/null || echo 0; }
# Label values come from files a human could edit: keep them to tag characters.
clean() { tr -cd 'A-Za-z0-9._-' <"$1" 2>/dev/null | cut -c1-64; }

metric() {   # name type help value
  printf '# HELP %s %s\n# TYPE %s %s\n%s %s\n' "$1" "$3" "$1" "$2" "$1" "$4"
}

write_metrics() {
  echo '# HELP node_filesystem_avail_bytes Space available to unprivileged users, from df.'
  echo '# TYPE node_filesystem_avail_bytes gauge'
  echo '# HELP node_filesystem_size_bytes Filesystem size, from df.'
  echo '# TYPE node_filesystem_size_bytes gauge'
  for pair in docker:/textfile host:/hb-state; do
    df -Pk "${pair#*:}" | awk -v d="${pair%%:*}" 'NR == 2 {
      printf "node_filesystem_avail_bytes{disk=\"%s\"} %.0f\n", d, $4 * 1024
      printf "node_filesystem_size_bytes{disk=\"%s\"} %.0f\n", d, $2 * 1024
    }'
  done

  tag="$(clean "${STATE}/current-tag")"
  color="$(clean "${STATE}/active-color")"
  echo '# HELP hb_release_info The release that is live, and the colour serving it.'
  echo '# TYPE hb_release_info gauge'
  [ -n "${tag}" ] && printf 'hb_release_info{tag="%s",color="%s"} 1\n' "${tag}" "${color:-blue}"
  metric hb_release_deployed_timestamp_seconds gauge "When the live release went live (0 = never)." "$(mtime "${STATE}/deployed-at")"
  metric hb_failed_releases gauge "Releases marked failed, which the watcher will not redeploy." "$(count "${STATE}/failed-releases")"
  metric hb_incident_reports gauge "Incident reports written by failed releases, ever." "$(count "${STATE}"/incidents/*.md)"
  metric hb_incident_reports_queued gauge "Incident reports waiting to be filed on GitHub." "$(count "${STATE}"/incidents/pending/*.md)"
  metric hb_planned_downtime gauge "1 while the backend is paused on purpose (hb pause)." "$(flag "${STATE}/offline")"
  metric hb_autodeploy_paused gauge "1 while the watcher is told not to deploy." "$(flag "${STATE}/autodeploy-paused")"
  # The lock is a directory; whether its holder is alive is a question for the
  # host (another pid namespace), so this says only that the lock is there.
  metric hb_deploy_lock_present gauge "1 while the deploy lock is held." "$(flag "${STATE}/deploy.lock")"
}

while :; do
  # Written beside the target and renamed, so node-exporter never serves half a file.
  if write_metrics >"${OUT}.tmp"; then mv "${OUT}.tmp" "${OUT}"; fi
  sleep 30
done
