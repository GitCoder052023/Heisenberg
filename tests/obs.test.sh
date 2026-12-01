# The observability stack: secrets, rendering, exposure, rules and dashboards.
# Offline: Docker is a stub. tests/e2e/obs.sh runs the same stack for real.

_OBS_TOKEN="123456789:AAtestTOKENtestTOKENtestTOKENtestTOK"
_OBS_CHAT="-1001234567890"

_obs_env() {   # token chat
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=%s\nGRAFANA_ADMIN_PASSWORD=grafana-test-pw\n' "$1" "$2" \
      >"${HOME}/.heisenberg/demo/observability.env" )
}

_obs_render() {   # extra config lines...
  write_config "$@"
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; echo "REDIS_PASSWORD=$(printf 'ab%.0s' {1..20})" >"${HOME}/.heisenberg/demo/app.env" )
  [[ -f "${HOME}/.heisenberg/demo/observability.env" ]] || _obs_env "" ""
  run "${HB}" obs render
  assert_rc 0
  OBS="${HOME}/.heisenberg/demo/config/observability"
  COMPOSE="$(cat "${OBS}/compose.yml")"
  PROM="$(cat "${OBS}/config/prometheus/prometheus.yml")"
}

# The compose file without its comments, which talk about what they rule out.
_obs_compose_code() { grep -vE '^[[:space:]]*#' <<<"${COMPOSE}"; }

# The lines of one service's block in the rendered compose file, comments excluded.
_obs_service() { _obs_compose_code | awk -v s="  $1:" '$0 == s {f=1; next} /^  [a-z]/ || /^[a-z]/ {f=0} f'; }

_obs_services() { awk '/^services:/{f=1; next} /^[a-z]/{f=0} f && /^  [a-z][a-z-]*:$/ {sub(/:$/, ""); print $1}' <<<"${COMPOSE}"; }

# --- Secrets ----------------------------------------------------------------------

test_obs_init_creates_a_private_env_file_once() {
  write_config
  run "${HB}" obs init
  assert_rc 0
  local f="${HOME}/.heisenberg/demo/observability.env"
  assert_eq "600" "$(file_mode "${f}")"
  assert_match "$(cat "${f}")" 'GRAFANA_ADMIN_PASSWORD=[0-9a-f]{48}'
  assert_contains "$(cat "${f}")" "TELEGRAM_BOT_TOKEN="
  echo "TELEGRAM_CHAT_ID=42" >>"${f}"
  run "${HB}" obs init
  assert_rc 0
  assert_contains "${OUT}" "already exists"
  assert_contains "$(cat "${f}")" "TELEGRAM_CHAT_ID=42" "init must never overwrite the secrets file"
}

test_obs_render_needs_the_env_file() {
  write_config
  run "${HB}" obs render
  assert_rc 1
  assert_contains "${OUT}" "hb obs init"
}

test_obs_render_refuses_an_env_file_others_can_read() {
  write_config
  _obs_env "" ""
  chmod 644 "${HOME}/.heisenberg/demo/observability.env"
  run "${HB}" obs render
  assert_rc 1
  assert_contains "${OUT}" "chmod 600"
}

test_obs_render_refuses_malformed_telegram_settings() {
  write_config
  _obs_env "${_OBS_TOKEN}" "@mygroup"
  run "${HB}" obs render
  assert_rc 1
  assert_contains "${OUT}" "TELEGRAM_CHAT_ID"
  _obs_env "not-a-token" "${_OBS_CHAT}"
  run "${HB}" obs render
  assert_rc 1
  assert_contains "${OUT}" "BotFather"
  _obs_env "${_OBS_TOKEN}" ""
  run "${HB}" obs render
  assert_rc 1
  assert_contains "${OUT}" "or neither"
}

test_obs_secrets_stay_out_of_the_config_tree() {
  _obs_env "${_OBS_TOKEN}" "${_OBS_CHAT}"
  _obs_render
  assert_eq "${_OBS_TOKEN}" "$(cat "${OBS}/secrets/alertmanager/telegram_bot_token")"
  assert_eq "grafana-test-pw" "$(cat "${OBS}/secrets/grafana/admin_password")"
  local leaks
  leaks="$(grep -rl -e "${_OBS_TOKEN#*:}" -e grafana-test-pw "${OBS}/config" "${OBS}/compose.yml" || true)"
  assert_eq "" "${leaks}" "a secret leaked into the rendered config"
  assert_contains "$(cat "${OBS}/config/alertmanager/alertmanager.yml")" "chat_id: ${_OBS_CHAT}"
  assert_contains "$(cat "${OBS}/config/alertmanager/alertmanager.yml")" "bot_token_file: /run/secrets/alertmanager/telegram_bot_token"
  assert_eq "700" "$(file_mode "${HOME}/.heisenberg/demo/config")"
  assert_eq "700" "$(file_mode "${OBS}")"
  assert_eq "700" "$(file_mode "${OBS}/secrets")"
  assert_eq "700" "$(file_mode "${OBS}/config")"
}

test_obs_each_service_mounts_only_its_own_secrets() {
  _obs_env "${_OBS_TOKEN}" "${_OBS_CHAT}"
  _obs_render "HB_REDIS=on"
  local mounts
  mounts="$(_obs_compose_code | grep '/secrets/' || true)"
  assert_contains "$(_obs_service alertmanager)" "/secrets/alertmanager:/run/secrets/alertmanager:ro"
  assert_contains "$(_obs_service grafana)" "/secrets/grafana:/run/secrets/grafana:ro"
  assert_contains "$(_obs_service redis-exporter)" "/secrets/redis-exporter:/run/secrets/redis-exporter:ro"
  assert_eq "3" "$(grep -c 'secrets/[a-z-]*:/run/secrets' <<<"${mounts}")" "a secrets directory is mounted somewhere else"
}

test_obs_without_telegram_alerts_still_route_but_go_nowhere() {
  _obs_render
  local am; am="$(cat "${OBS}/config/alertmanager/alertmanager.yml")"
  assert_contains "${am}" "- name: telegram"
  assert_not_contains "${am}" "telegram_configs"
  assert_no_file "${OBS}/secrets/alertmanager/telegram_bot_token"
}

# --- Exposure and hardening ------------------------------------------------------------

test_obs_only_three_uis_publish_and_only_on_loopback() {
  _obs_render "HB_REDIS=on" "HB_APP_METRICS_PATH=/metrics"
  local published
  published="$(grep -A2 '^    ports:' <<<"${COMPOSE}" | grep -E '^\s+- ' || true)"
  assert_eq "3" "$(wc -l <<<"${published}" | tr -d ' ')"
  assert_contains "${published}" '"127.0.0.1:3000:3000"'
  assert_contains "${published}" '"127.0.0.1:9090:9090"'
  assert_contains "${published}" '"127.0.0.1:9093:9093"'
  local s
  for s in prometheus alertmanager grafana; do
    assert_contains "$(_obs_service "${s}")" "ports:"
  done
}

test_obs_every_image_is_pinned_by_digest() {
  _obs_render "HB_REDIS=on"
  local images n
  images="$(grep -E '^    image: ' <<<"${COMPOSE}")"
  n="$(_obs_services | wc -l | tr -d ' ')"
  assert_eq "${n}" "$(wc -l <<<"${images}" | tr -d ' ')" "every service needs an image"
  while IFS= read -r line; do
    assert_match "${line}" ':[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}"$' "not pinned by tag and digest"
  done <<<"${images}"
}

test_obs_every_service_is_hardened() {
  _obs_render "HB_REDIS=on"
  _obs_assert_hardened
}

# The properties every render keeps, on whichever platform rendered it.
_obs_assert_hardened() {
  local anchor s block
  anchor="$(sed -n '/^x-hardening:/,/^services:/p' <<<"${COMPOSE}")"
  assert_contains "${anchor}" "read_only: true"
  assert_contains "${anchor}" "cap_drop: [ALL]"
  assert_contains "${anchor}" "no-new-privileges:true"
  assert_contains "${anchor}" "restart: unless-stopped"
  for s in $(_obs_services); do
    block="$(_obs_service "${s}")"
    assert_contains "${block}" "<<: *hardening" "${s} does not merge the hardening anchor"
    assert_match "${block}" "mem_limit: [0-9]+m" "${s} has no memory limit"
    assert_match "${block}" "cpus: [0-9.]+" "${s} has no CPU limit"
    assert_match "${block}" "pids_limit: [0-9]+" "${s} has no pids limit"
    assert_not_contains "${block}" "cap_add" "${s} adds capabilities back"
    assert_not_contains "${block}" "privileged" "${s} is privileged"
    assert_not_contains "${block}" "pid:" "${s} shares a pid namespace"
    assert_not_contains "${block}" "read_only: false" "${s} has a writable root filesystem"
  done
  for s in prometheus alertmanager loki alloy grafana node-exporter redis-exporter nginx-exporter blackbox; do
    assert_match "$(_obs_service "${s}")" 'user: "[1-9][0-9]*:' "${s} must run as non-root"
  done
  assert_contains "$(_obs_service state-probe)" "network_mode: none"
  assert_not_contains "${COMPOSE}" "network_mode: host" "a container shares the host's network"
}

test_obs_hardening_holds_on_both_platforms() {
  local os
  for os in darwin linux; do
    export HB_OS="${os}"
    _obs_render "HB_REDIS=on" "HB_APP_METRICS_PATH=/metrics"
    _obs_assert_hardened
    assert_eq "1" "$(_obs_compose_code | grep -cF 'docker.sock')" "${os}: only the socket proxy mounts the Docker socket"
    assert_not_contains "${COMPOSE}" "_edge" "${os}: joined the app's edge network"
    local published; published="$(grep -A2 '^    ports:' <<<"${COMPOSE}" | grep -E '^\s+- ' || true)"
    assert_eq "3" "$(wc -l <<<"${published}" | tr -d ' ')" "${os}: something else publishes a port"
  done
}

test_obs_node_exporter_reports_the_linux_host() {
  export HB_OS=linux
  _obs_render
  local ne; ne="$(_obs_service node-exporter)"
  assert_contains "${ne}" "- /proc:/host/proc:ro"
  assert_contains "${ne}" "- /sys:/host/sys:ro"
  assert_contains "${ne}" "--path.procfs=/host/proc"
  assert_contains "${ne}" "--path.sysfs=/host/sys"
  assert_contains "${ne}" "--collector.meminfo"
  assert_contains "${ne}" "--collector.cpu"
  assert_contains "${ne}" "--collector.textfile.directory=/textfile"
  assert_contains "${ne}" "node_textfile:/textfile:ro"
  # Disks stay state-probe's, labelled: an unlabelled filesystem collector
  # would land in every by-disk panel and rule.
  assert_not_contains "${ne}" "collector.filesystem"
  assert_not_contains "${ne}" ":/host/root"
  assert_not_contains "${ne}" ":rw"
  assert_contains "${ne}" "networks: [obs]"
}

test_obs_node_exporter_on_macos_serves_only_the_textfile() {
  # On macOS /proc would be Docker Desktop's VM, not the Mac.
  export HB_OS=darwin
  _obs_render
  local ne; ne="$(_obs_service node-exporter)"
  assert_not_contains "${ne}" "/proc"
  assert_not_contains "${ne}" "/sys"
  assert_not_contains "${ne}" "--collector.cpu"
  assert_contains "${ne}" "--collector.textfile.directory=/textfile"
}

test_obs_rerender_updates_the_tree_in_place_without_rsync() {
  # The containers bind-mount these directories: a re-render must change what
  # is in them, never swap them for new ones. And minimal Linux has no rsync.
  stub_recording rsync 'exit 1'
  _obs_render
  local ino_cfg ino_prom ino_loki ino_secrets
  _ino() { ls -di "$1" | awk '{ print $1 }'; }
  ino_cfg="$(_ino "${OBS}/config")"; ino_prom="$(_ino "${OBS}/config/prometheus")"
  ino_secrets="$(_ino "${OBS}/secrets")"; ino_loki="$(_ino "${OBS}/config/loki/loki.yml")"
  _obs_render "HB_REDIS=on" "HB_APP_METRICS_PATH=/metrics"
  assert_eq "${ino_cfg}" "$(_ino "${OBS}/config")" "config/ was replaced"
  assert_eq "${ino_prom}" "$(_ino "${OBS}/config/prometheus")" "config/prometheus/ was replaced"
  assert_eq "${ino_secrets}" "$(_ino "${OBS}/secrets")" "secrets/ was replaced"
  assert_eq "${ino_loki}" "$(_ino "${OBS}/config/loki/loki.yml")" "an unchanged file was rewritten"
  assert_contains "$(cat "${OBS}/config/prometheus/prometheus.yml")" "job_name: redis"
  assert_file "${OBS}/config/prometheus/rules/redis.yml"
  assert_file "${OBS}/secrets/redis-exporter/passwords.json"
  assert_eq "700" "$(file_mode "${OBS}/secrets")"
  assert_eq "644" "$(file_mode "${OBS}/secrets/redis-exporter/passwords.json")"
  assert_eq "755" "$(file_mode "${OBS}/config/probe/state-probe.sh")"
  _obs_render
  assert_no_file "${OBS}/secrets/redis-exporter" "a directory no longer rendered was left behind"
  assert_no_file "${OBS}/config/grafana/dashboards/app.json"
  assert_eq "" "$(find "${OBS}" -name '*.hb-new')" "a temporary copy was left behind"
  assert_eq "" "$(calls rsync)"
}

test_obs_only_the_socket_proxy_mounts_the_docker_socket() {
  _obs_render
  assert_eq "1" "$(_obs_compose_code | grep -cF 'docker.sock')"
  local proxy; proxy="$(_obs_service docker-socket-proxy)"
  assert_contains "${proxy}" "/var/run/docker.sock:/var/run/docker.sock:ro"
  assert_contains "${proxy}" "POST: 0"
  local api
  for api in EXEC IMAGES VOLUMES BUILD SECRETS AUTH SERVICES SWARM PLUGINS SYSTEM; do
    assert_not_contains "${proxy}" "${api}:" "the socket proxy opens ${api}"
  done
  # containerd's socket is as powerful as Docker's: cAdvisor alone, on the
  # internal network only, with no port.
  assert_eq "1" "$(_obs_compose_code | grep -cF 'containerd.sock:')"
  local cadvisor; cadvisor="$(_obs_service cadvisor)"
  assert_contains "${cadvisor}" "containerd.sock:ro"
  assert_contains "${cadvisor}" "networks: [obs]"
  assert_not_contains "${cadvisor}" "ports:"
}

test_obs_never_joins_the_app_edge_network() {
  _obs_render "HB_REDIS=on"
  assert_not_contains "${COMPOSE}" "_edge"
  assert_contains "${COMPOSE}" 'name: "hb-demo_internal"'
  local users
  users="$(for s in $(_obs_services); do _obs_service "${s}" | grep -q 'app_internal' && echo "${s}"; done)"
  assert_eq "redis-exporter" "${users}" "only redis-exporter may join the app's internal network"
  # The gateway is reached through the Mac's loopback.
  assert_contains "${PROM}" '"http://host.docker.internal:8091/ready"'
  assert_contains "$(_obs_service nginx-exporter)" "http://host.docker.internal:8091/nginx-status"
  # Pinned, not left to Docker's DNS, which forgets the name once its servers are set by hand.
  local s
  for s in prometheus nginx-exporter blackbox; do
    assert_contains "$(_obs_service "${s}")" 'extra_hosts: ["host.docker.internal:host-gateway"]'
  done
}

test_obs_internal_network_has_no_route_out() {
  _obs_render "HB_REDIS=on"
  assert_contains "$(sed -n '/^networks:/,$p' <<<"${COMPOSE}")" "internal: true"
  local s
  for s in loki alloy cadvisor docker-socket-proxy node-exporter redis-exporter; do
    assert_not_contains "$(_obs_service "${s}")" "obs_egress" "${s} has a route out"
  done
}

test_obs_project_is_the_configured_one() {
  _obs_render "HB_OBS_PROJECT=watchers"
  assert_contains "${COMPOSE}" 'name: "watchers"'
}

# --- What is scraped, probed and kept ---------------------------------------------------

test_obs_state_probe_reads_only_what_is_mounted() {
  _obs_render
  local block paths p
  block="$(_obs_service state-probe)"
  paths="$(grep -oE '(OUT|STATE)=/[a-z-]+|[a-z]+:/[a-z-]+' "${HB_HOME}/observability/probe/state-probe.sh" | sed 's/^[^/]*//' | sort -u)"
  assert_contains "${paths}" "/hb-state"
  for p in ${paths}; do
    assert_contains "${block}" ":${p}" "state-probe.sh reads ${p}, which the container does not mount"
  done
  assert_not_contains "${block}" ".heisenberg/demo:" "HB_ROOT holds the app's secrets; only the state directory is mounted"
}

test_obs_redis_is_watched_only_when_on() {
  _obs_render
  _obs_services | grep -qx redis-exporter && _hb_t_fail "redis-exporter runs without Redis"
  assert_not_contains "${PROM}" "job_name: redis"
  assert_no_file "${OBS}/config/prometheus/rules/redis.yml"
  assert_no_file "${OBS}/config/grafana/dashboards/redis.json"
  _obs_render "HB_REDIS=on"
  assert_contains "${PROM}" "job_name: redis"
  assert_file "${OBS}/config/prometheus/rules/redis.yml"
  assert_file "${OBS}/config/grafana/dashboards/redis.json"
  assert_eq "{\"redis://redis:6379\":\"$(printf 'ab%.0s' {1..20})\"}" "$(cat "${OBS}/secrets/redis-exporter/passwords.json")"
}

test_obs_turning_a_feature_off_removes_its_files() {
  _obs_render "HB_REDIS=on" "HB_APP_METRICS_PATH=/metrics"
  _obs_render
  assert_no_file "${OBS}/config/prometheus/rules/redis.yml"
  assert_no_file "${OBS}/config/prometheus/rules/app-metrics.yml"
  assert_no_file "${OBS}/secrets/redis-exporter/passwords.json"
}

test_obs_redis_needs_the_app_password() {
  write_config "HB_REDIS=on"
  _obs_env "" ""
  ( umask 077; echo "OTHER=1" >"${HOME}/.heisenberg/demo/app.env" )
  run "${HB}" obs render
  assert_rc 1
  assert_contains "${OUT}" "REDIS_PASSWORD"
}

test_obs_app_metrics_are_scraped_only_with_a_path() {
  _obs_render
  assert_not_contains "${PROM}" "job_name: app"
  assert_no_file "${OBS}/config/prometheus/rules/app-metrics.yml"
  assert_no_file "${OBS}/config/grafana/dashboards/app.json"
  _obs_render "HB_APP_METRICS_PATH=/internal/metrics" "HB_ADMIN_PORT=9191"
  assert_contains "${PROM}" 'metrics_path: "/internal/metrics"'
  assert_contains "${PROM}" '"host.docker.internal:9191"'
  assert_file "${OBS}/config/prometheus/rules/app-metrics.yml"
  assert_file "${OBS}/config/grafana/dashboards/app.json"
}

test_obs_probes_target_the_configured_endpoints() {
  _obs_render "HB_HEALTH_PATH=/livez" "HB_READY_PATH=/readyz" "HB_TUNNEL_METRICS_PORT=20555" \
    "HB_OBS_PROBE_URLS='https://www.example.com https://app.example.com/login?x=1'" \
    "HB_READY_MATCH=\"it's \\\"UP\\\"\""
  assert_contains "${PROM}" '"https://api.example.com/livez"'
  assert_contains "${PROM}" '"http://host.docker.internal:8091/readyz"'
  assert_contains "${PROM}" '"http://host.docker.internal:20555/ready"'
  assert_contains "${PROM}" '"host.docker.internal:20555"'
  assert_contains "${PROM}" '- targets: ["https://www.example.com"]'
  assert_contains "${PROM}" '- targets: ["https://app.example.com/login?x=1"]'
  assert_eq "2" "$(grep -c 'probe: external' <<<"${PROM}")"
  assert_contains "$(cat "${OBS}/config/blackbox/blackbox.yml")" "fail_if_body_not_matches_regexp: ['it''s \"UP\"']"
}

test_obs_ready_body_is_not_matched_without_a_pattern() {
  _obs_render
  assert_not_contains "$(cat "${OBS}/config/blackbox/blackbox.yml")" "fail_if_body_not_matches_regexp"
}

test_obs_only_the_two_stacks_are_kept() {
  _obs_render
  assert_contains "${PROM}" 'regex: "hb-demo"'
  assert_contains "${PROM}" 'regex: "hb-demo-obs"'
  assert_contains "${PROM}" "regex: app|obs"
  local alloy; alloy="$(cat "${OBS}/config/alloy/config.alloy")"
  assert_contains "${alloy}" 'regex         = "hb-demo"'
  assert_contains "${alloy}" 'regex         = "hb-demo-obs"'
  assert_contains "${PROM}" 'app: "demo"'
}

test_obs_crash_pattern_is_escaped_for_alloy() {
  _obs_render "HB_CRASH_PATTERN='said \"boom\"|Traceback \\(most'"
  assert_contains "$(cat "${OBS}/config/alloy/config.alloy")" 'expression = "(?P<crash>(?:said \"boom\"|Traceback \\(most))"'
}

test_obs_retention_follows_the_settings() {
  _obs_render "HB_LOG_RETENTION_DAYS=400" "HB_METRICS_RETENTION_DAYS=60" "HB_METRICS_RETENTION_SIZE=20GB"
  local loki; loki="$(cat "${OBS}/config/loki/loki.yml")"
  assert_contains "${loki}" "retention_period: 9600h"
  assert_contains "${loki}" "max_query_lookback: 9600h"
  assert_contains "${loki}" "period: 744h"
  assert_contains "${loki}" "reject_old_samples_max_age: 720h"
  assert_contains "${loki}" "retention_enabled: true"
  assert_contains "${loki}" "chunk_encoding: gzip"
  assert_contains "${COMPOSE}" '"--storage.tsdb.retention.time=60d"'
  assert_contains "${COMPOSE}" '"--storage.tsdb.retention.size=20GB"'
  # Shorter than a month: nothing is kept, or accepted, past the retention.
  _obs_render "HB_LOG_RETENTION_DAYS=7"
  loki="$(cat "${OBS}/config/loki/loki.yml")"
  assert_contains "${loki}" "retention_period: 168h"
  assert_contains "${loki}" "period: 168h"
  assert_contains "${loki}" "reject_old_samples_max_age: 168h"
}

test_obs_alert_times_use_the_configured_zone() {
  _obs_render "HB_OBS_TIMEZONE=America/New_York"
  assert_contains "$(cat "${OBS}/config/alertmanager/templates/telegram.tmpl")" 'tz "America/New_York"'
}

test_obs_renders_no_placeholder_and_no_template() {
  _obs_render "HB_REDIS=on" "HB_APP_METRICS_PATH=/metrics"
  local left
  left="$(grep -rlE '__[A-Z][A-Z0-9_]*__' "${OBS}" || true)"
  assert_eq "" "${left}" "unrendered placeholders"
  assert_eq "" "$(find "${OBS}" -name '*.template')" "a template was copied as-is"
  assert_no_file "${HOME}/.heisenberg/demo/config/observability.next"
}

test_obs_settings_are_validated() {
  # As overrides, so the format checks run on values the manifest's types let through.
  write_config
  run env "HB_OBS_TIMEZONE=Not a zone" "HB_METRICS_RETENTION_SIZE=8G" "HB_OBS_PROBE_URLS=ftp://x" \
    "HB_OBS_PROJECT=hb-demo" "HB_LOG_RETENTION_DAYS=0" "HB_CRASH_PATTERN=a
b" "${HB}" config --check
  assert_rc 1
  assert_contains "${OUT}" "HB_OBS_TIMEZONE"
  assert_contains "${OUT}" "HB_METRICS_RETENTION_SIZE"
  assert_contains "${OUT}" "HB_OBS_PROBE_URLS: 'ftp://x'"
  assert_contains "${OUT}" "HB_OBS_PROJECT must differ"
  assert_contains "${OUT}" "HB_LOG_RETENTION_DAYS must be at least 1"
  assert_contains "${OUT}" "HB_CRASH_PATTERN may not contain newlines"
}

test_obs_defaults_are_valid() {
  write_config
  run "${HB}" config --check
  assert_rc 0
}

# --- Alert rules ---------------------------------------------------------------------------

# One line per alert: "<file> <name> <flags>", flags naming what it carries.
_obs_alerts() {
  awk '
    function flush() { if (name != "") print FILENAME_ " " name " " flags; name = ""; flags = "" }
    FNR == 1 { flush(); FILENAME_ = FILENAME }
    /^      - (alert|record): / { flush() }
    /^      - alert: / { name = $3 }
    name != "" && /severity: (critical|warning)[ ,}]/ { flags = flags " severity" }
    name != "" && /incident: [a-z]+[ ,}]/ { flags = flags " incident" }
    name != "" && /^          summary: / { flags = flags " summary" }
    name != "" && /^          description: / { flags = flags " description" }
    name != "" && /^          first_response: / { flags = flags " first_response" }
    END { flush() }
  ' "${HB_HOME}"/observability/prometheus/rules/*.yml
}

test_obs_every_alert_is_actionable() {
  local alerts line
  alerts="$(_obs_alerts)"
  assert_match "$(wc -l <<<"${alerts}" | tr -d ' ')" '^[2-9][0-9]$' "expected a few dozen alerts"
  while IFS= read -r line; do
    for f in severity incident summary description first_response; do
      assert_contains "${line}" " ${f}" "an alert has no ${f}: ${line}"
    done
  done <<<"${alerts}"
}

test_obs_alerts_cover_what_matters() {
  local names a
  names="$(_obs_alerts | awk '{ print $2 }' | sort -u)"
  for a in PublicEndpointDown OriginNotReady TunnelDown TlsCertificateExpiringSoon ExternalProbeDown \
           ContainerMissing ContainerRestarted ContainerCrashLooping ContainerOomKilled ContainerMemoryHigh \
           GatewayHigh5xxRate AppErrorLogsElevated AppCrashLogged DiskSpaceLow DiskSpaceCritical HostProbeStale \
           ReleaseFailed IncidentReportsQueued PlannedDowntime RedisDown RedisMemoryHigh AppMetricsUnavailable \
           ScrapeTargetDown LogsDropped AlertNotificationsFailing PrometheusRuleFailures; do
    grep -qx "${a}" <<<"${names}" || _hb_t_fail "alert ${a} is missing"
  done
}

test_obs_every_alert_has_a_unit_test_or_a_reason() {
  # The cases pin the decisions the rules make; these are simple thresholds
  # whose expression promtool check already parses.
  local tested untested a
  tested="$(sed -n 's/^ *alertname: //p' "${HB_HOME}/observability/prometheus/tests/alerts.test.yml" | sort -u)"
  untested="OriginNotReady TlsCertificateExpiringSoon ExternalProbeDown ContainerCrashLooping ContainerOomKilled
            ContainerMemoryHigh DiskSpaceCritical IncidentReportsQueued RedisDown AppMetricsUnavailable
            ScrapeTargetDown LogsDropped AlertNotificationsFailing PrometheusRuleFailures"
  for a in $(_obs_alerts | awk '{ print $2 }' | sort -u); do
    grep -qx "${a}" <<<"${tested}" && continue
    [[ " ${untested//$'\n'/ } " == *" ${a} "* ]] || _hb_t_fail "alert ${a} has no case in alerts.test.yml"
  done
}

test_obs_alertmanager_groups_by_incident_and_reads_the_token_from_a_file() {
  local am; am="$(cat "${HB_HOME}/observability/alertmanager/alertmanager.yml.template")"
  assert_contains "${am}" "group_by: [incident]"
  assert_not_contains "${am}" "bot_token:"
  assert_contains "${am}" 'source_matchers: [alertname="PlannedDowntime"]'
}

test_obs_alerts_name_only_dashboards_that_exist() {
  local titles wanted
  titles="$(sed -n 's/^  "title": "\(.*\)",$/\1/p' "${HB_HOME}"/observability/grafana/dashboards/*.json)"
  wanted="$(grep -ohE 'Grafana -> Heisenberg [A-Za-z&]+( [a-z]+)?' "${HB_HOME}"/observability/prometheus/rules/*.yml | sed 's/^Grafana -> //' | sort -u)"
  assert_match "${wanted}" 'Heisenberg' "no alert points at a dashboard"
  while IFS= read -r w; do
    grep -qxF "${w}" <<<"${titles}" || _hb_t_fail "an alert points at dashboard \"${w}\", which does not exist"
  done <<<"${wanted}"
}

# --- Dashboards ------------------------------------------------------------------------------

test_obs_dashboards_are_valid_json_with_unique_uids_and_known_datasources() {
  local dir="${HB_HOME}/observability/grafana/dashboards"
  run node -e '
      const fs = require("fs");
      const uids = {}, allowed = ["prometheus", "loki", "alertmanager", "-- Grafana --", "grafana"], out = [];
      for (const f of process.argv.slice(1)) {
        let d;
        try { d = JSON.parse(fs.readFileSync(f, "utf8")); } catch (e) { out.push("invalid JSON: " + f); continue; }
        if (uids[d.uid]) out.push("duplicate uid " + d.uid);
        uids[d.uid] = 1;
        if (!/^hb-/.test(d.uid)) out.push("uid without the hb- prefix: " + d.uid);
        if (!(d.tags || []).includes("heisenberg")) out.push("no heisenberg tag: " + f);
        const walk = (x) => {
          if (x && typeof x === "object") {
            if (x.datasource && x.datasource.uid && !allowed.includes(x.datasource.uid) && !x.datasource.uid.startsWith("$"))
              out.push(f + " names datasource " + x.datasource.uid);
            Object.values(x).forEach(walk);
          }
        };
        walk(d);
      }
      process.stdout.write(out.join("\n") || "ok " + Object.keys(uids).length);' "${dir}"/*.json
  assert_rc 0
  assert_eq "ok $(ls "${dir}"/*.json | wc -l | tr -d ' ')" "${OUT}"
}

test_obs_home_dashboard_exists() {
  _obs_render
  local home
  home="$(sed -n 's|.*GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH: /var/lib/grafana/dashboards/||p' <<<"${COMPOSE}")"
  assert_file "${OBS}/config/grafana/dashboards/${home}"
}

# --- Lifecycle (Docker stubbed) ---------------------------------------------------------------

test_obs_up_needs_docker() {
  _obs_render
  stub docker 'exit 1'
  run "${HB}" obs up
  assert_rc 1
  assert_contains "${OUT}" "Docker daemon is not running"
}

test_obs_up_validates_before_starting() {
  _obs_render
  stub_recording docker 'case "$1 $2" in "run --rm") [[ "$*" == *"check config"* ]] && { echo "bad config"; exit 1; } ;; esac; exit 0'
  run "${HB}" obs up
  assert_rc 1
  assert_contains "${OUT}" "promtool check config"
  assert_not_contains "$(calls docker)" " up -d" "the stack started with a config promtool rejected"
}

test_obs_up_needs_the_app_network_when_redis_is_on() {
  _obs_render "HB_REDIS=on"
  stub_recording docker 'case "$1 $2" in "network inspect") exit 1 ;; esac; exit 0'
  run "${HB}" obs up
  assert_rc 1
  assert_contains "${OUT}" "hb-demo_internal not found"
  assert_not_contains "$(calls docker)" " up -d"
}

test_obs_down_keeps_the_volumes() {
  _obs_render
  stub_recording docker 'exit 0'
  run "${HB}" obs down
  assert_rc 0
  local c; c="$(calls docker | grep compose)"
  assert_contains "${c}" "compose -p hb-demo-obs -f ${OBS}/compose.yml down --remove-orphans"
  assert_not_contains "${c}" " -v" "down must never delete the metrics and logs"
}

test_obs_down_never_touches_the_app_stack() {
  _obs_render
  stub_recording docker 'exit 0'
  run "${HB}" obs down
  assert_not_contains "$(calls docker)" "-p hb-demo "
}

test_obs_status_reads_targets_probes_and_alerts() {
  _obs_render
  stub docker 'echo "SERVICE  STATUS"'
  stub curl 'case "$*" in
    *"match[]=up"*) printf "%s\n" "# TYPE up untyped" "up{app=\"demo\",instance=\"cadvisor:8080\",job=\"cadvisor\"} 1 1" "up{app=\"demo\",instance=\"x\",job=\"tunnel\"} 0 1" ;;
    *"match[]=probe_success"*) printf "%s\n" "probe_success{instance=\"http://host.docker.internal:8091/ready\",job=\"probe-http\",probe=\"origin_ready\"} 1 1" ;;
    *"match[]=ALERTS"*) printf "%s\n" "ALERTS{alertname=\"TunnelDown\",alertstate=\"firing\",incident=\"app\",severity=\"critical\"} 1 1" ;;
  esac'
  run "${HB}" obs status
  assert_rc 0
  assert_contains "${OUT}" "up    cadvisor"
  assert_contains "${OUT}" "DOWN  tunnel"
  assert_contains "${OUT}" "up    probe origin_ready (http://host.docker.internal:8091/ready)"
  assert_contains "${OUT}" "critical TunnelDown"
}

test_obs_unknown_action_is_refused() {
  write_config
  run "${HB}" obs restart
  assert_rc 1
  assert_contains "${OUT}" "unknown action"
}
