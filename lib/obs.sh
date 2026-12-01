# The observability stack: metrics, logs, dashboards and Telegram alerts.
# shellcheck shell=bash
#
# Prometheus, Alertmanager, Loki, Grafana Alloy, Grafana and the exporters, as a
# compose project of its own (HB_OBS_PROJECT) beside the app stack. Nothing here
# is on the request path, and nothing here starts, stops or reconfigures the app
# stack: stop this whole project and the backend serves exactly as before.
#
# Rendered into $HB_OBS_DIR, inside HB_RENDERED (mode 700):
#   compose.yml           the stack
#   config/<service>/     what each service mounts, read-only
#   secrets/<service>/    the Telegram token, Grafana's password, Redis's password
#
# HOW IT REACHES THE APP STACK
#   The gateway's admin listener (readiness, the app's metrics, nginx's
#   stub_status) and cloudflared's metrics are reached the way an operator
#   reaches them: through the host's loopback, as host.docker.internal:<port>.
#   That name is pinned with extra_hosts (host-gateway) rather than left to
#   Docker's DNS: once Docker's DNS servers are set by hand (a common fix for
#   slow IPv6 lookups), the embedded resolver no longer knows the name, and
#   every probe and scrape of the gateway fails with "no such host".
#   Docker Desktop (macOS, and Linux) hands those connections to nginx from
#   the edge network's gateway address, which is inside HB_SUBNET, so the admin
#   server's `allow` admits them. Docker Engine on Linux resolves host-gateway
#   to the host's bridge address instead, which reaches what listens there but
#   not a port published on 127.0.0.1 only; docs/linux.md has what that needs. Nothing here joins the app's edge network, on purpose: a
#   container there could talk to the app containers directly, past the
#   gateway, and would pin the network so the app stack could not remove it;
#   and this stack would not start until the app stack had. The one exception
#   is redis-exporter, which has to reach redis:6379 and so joins the app's
#   internal network (no route out, nothing published) when HB_REDIS=on.

hb_use state stack compose

HB_OBS_DIR="${HB_RENDERED}/observability"
_HB_OBS_SRC="${HB_HOME}/observability"

# Pinned by tag AND digest, so `hb obs up` never runs something nobody chose.
# Bump the tag and the digest together (docker buildx imagetools inspect
# <image>:<tag> prints the digest), then run tests/e2e/obs.sh: it validates
# every config with the new binaries.
HB_OBS_IMAGE_PROMETHEUS="prom/prometheus:v3.13.5@sha256:aafa9d694e6a883c02db516d9f6e5b84e14195f49a2a6456a4cca815edda72b9"
HB_OBS_IMAGE_ALERTMANAGER="prom/alertmanager:v0.34.2@sha256:39d8bb3966c694a124428a3a88fbcffd40bd069129ecd47c059f8a3f17c55f3b"
HB_OBS_IMAGE_LOKI="grafana/loki:3.7.9@sha256:0db216b630ae1f348a1584c67f3cead8b4c1fc839169a39501db664744158e28"
HB_OBS_IMAGE_ALLOY="grafana/alloy:v1.21.3@sha256:8ab871206bd2d8f89277f53abffee5f452a293980788d52f85fa183a87a505a4"
HB_OBS_IMAGE_GRAFANA="grafana/grafana:12.4.14@sha256:ae509d9ae8c1021ca32ec370a9ca975d40165eda9fccd1e1102d317ff8787cd7"
HB_OBS_IMAGE_SOCKET_PROXY="tecnativa/docker-socket-proxy:v0.5.0@sha256:1f5038b54f06c3e18422902cf00ba21803d1c97805aae032e5e6673d532d3459"
HB_OBS_IMAGE_CADVISOR="ghcr.io/google/cadvisor:v0.60.6@sha256:b8e7d1093144fd088f425ff003d75a4aa405de075db78dae3bc563730b1bd07a"
HB_OBS_IMAGE_NODE_EXPORTER="prom/node-exporter:v1.12.1@sha256:1b4e4438faca4dd7e001dd445d161a4a2091b0fededa84093b3a8dfeae1f1be0"
HB_OBS_IMAGE_REDIS_EXPORTER="oliver006/redis_exporter:v1.96.0@sha256:3d57b9eb142a62ffc600063606a41cd471cd53d81bed10be5b56b3a8918f2c26"
HB_OBS_IMAGE_NGINX_EXPORTER="nginx/nginx-prometheus-exporter:1.5.3@sha256:85666e7fde7e253f1c6d978f9a961245df4c9cdb7677e1866d9bb28e8f9ee41d"
HB_OBS_IMAGE_BLACKBOX="prom/blackbox-exporter:v0.29.1@sha256:ea1c7aa3ef3f307cd03e85f34abb604478ccb90b567fc690da0cd9776da76b13"

hb_obs_compose() {
  "${HB_DOCKER_BIN}" compose -p "${HB_OBS_PROJECT}" -f "${HB_OBS_DIR}/compose.yml" "$@"
}

# --- Secrets ------------------------------------------------------------------------
# HB_OBS_ENV_FILE holds KEY=value lines, mode 600, outside any checkout. It is
# read line by line, never sourced: a secrets file must not be executed.

HB_OBS_TELEGRAM_TOKEN=""
HB_OBS_TELEGRAM_CHAT=""
HB_OBS_GRAFANA_PASSWORD=""

hb_obs_init_env() {
  local f="${HB_OBS_ENV_FILE}" password
  if [[ -f "${f}" ]]; then
    hb_info "${f} already exists; leaving it alone"
    return 0
  fi
  password="$(openssl rand -hex 24)" || hb_fail "openssl could not generate a password"
  mkdir -p "$(dirname "${f}")"
  (
    umask 077
    cat >"${f}.tmp.$$" <<EOF
# Heisenberg observability secrets for ${HB_APP_NAME}. Mode 600; never commit.
# Read by hb obs, which renders them into a mode-700 directory for the containers.

# From @BotFather in Telegram: /newbot, then send the new bot a message and read
# the chat id from https://api.telegram.org/bot<token>/getUpdates
# (message.chat.id; a group's id is negative). Empty = alerts fire, but go
# nowhere except Grafana and Alertmanager's UI.
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=

# Grafana's admin password (user: admin). Generated; change it here, then hb obs up.
GRAFANA_ADMIN_PASSWORD=${password}
EOF
    mv "${f}.tmp.$$" "${f}"
  )
  chmod 600 "${f}"
  hb_info "created ${f} (mode 600)"
}

hb_obs_load_env() {
  local f="${HB_OBS_ENV_FILE}" mode
  [[ -f "${f}" ]] || hb_fail "${f} not found. Create it with: hb obs init"
  mode="$(hb_file_mode "${f}")"
  [[ "${mode}" == "600" ]] || \
    hb_fail "${f} is mode ${mode}; it holds the Telegram bot token and Grafana's password. Run: chmod 600 ${f}"
  HB_OBS_TELEGRAM_TOKEN="$(hb_env_get "${f}" TELEGRAM_BOT_TOKEN || true)"
  HB_OBS_TELEGRAM_CHAT="$(hb_env_get "${f}" TELEGRAM_CHAT_ID || true)"
  HB_OBS_GRAFANA_PASSWORD="$(hb_env_get "${f}" GRAFANA_ADMIN_PASSWORD || true)"
  [[ -n "${HB_OBS_GRAFANA_PASSWORD}" ]] || hb_fail "GRAFANA_ADMIN_PASSWORD is empty in ${f}"
  if [[ -n "${HB_OBS_TELEGRAM_TOKEN}${HB_OBS_TELEGRAM_CHAT}" ]]; then
    [[ -n "${HB_OBS_TELEGRAM_TOKEN}" && -n "${HB_OBS_TELEGRAM_CHAT}" ]] || \
      hb_fail "set both TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID in ${f}, or neither"
    [[ "${HB_OBS_TELEGRAM_TOKEN}" =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]] || \
      hb_fail "TELEGRAM_BOT_TOKEN in ${f} does not look like a BotFather token (digits:secret)"
    [[ "${HB_OBS_TELEGRAM_CHAT}" =~ ^-?[0-9]+$ ]] || \
      hb_fail "TELEGRAM_CHAT_ID in ${f} must be a number (a group's id is negative)"
  fi
  return 0
}

hb_obs_telegram_on() { [[ -n "${HB_OBS_TELEGRAM_TOKEN}" && -n "${HB_OBS_TELEGRAM_CHAT}" ]]; }

# --- Rendering -----------------------------------------------------------------------

# Replaces the line that is exactly $2 with the (multi-line) text $3. Multi-line
# values cannot go through sed; awk -v cannot carry newlines on BSD awk, ENVIRON can.
_hb_obs_splice() {
  HB_SPLICE="$3" awk -v m="$2" '{ if ($0 == m) print ENVIRON["HB_SPLICE"]; else print }' "$1" >"$1.tmp"
  mv "$1.tmp" "$1"
}

_hb_obs_min() { if (($1 < $2)); then echo "$1"; else echo "$2"; fi; }

# A single-quoted YAML scalar: only ' needs escaping, by doubling it.
_hb_obs_ysq() { local q="'"; printf "'%s'" "${1//${q}/${q}${q}}"; }

_hb_obs_prometheus_yml() {
  # Project names are validated to [a-z0-9_-], so they are safe in a regex.
  cat <<EOF
# Rendered by hb obs from heisenberg.json. Do not edit: rewritten by hb obs up.
#
# Every target is read-only. host.docker.internal is the host's loopback, where
# the gateway's admin port (${HB_ADMIN_PORT}) and cloudflared's metrics
# (${HB_TUNNEL_METRICS_PORT}) answer only to this machine.

global:
  scrape_interval: 15s
  scrape_timeout: 10s
  evaluation_interval: 15s
  # On every alert, so one Telegram chat can serve several apps.
  external_labels:
    app: $(_hb_yq "${HB_APP_NAME}")

alerting:
  alertmanagers:
    - static_configs:
        - targets: ["alertmanager:9093"]

rule_files:
  - /etc/prometheus/rules/*.yml

scrape_configs:
  # --- Containers ------------------------------------------------------------
  - job_name: cadvisor
    scrape_interval: 30s
    static_configs:
      - targets: ["cadvisor:8080"]
    metric_relabel_configs:
      # cAdvisor sees every container on the host. Only the app stack
      # (stack="app") and this one (stack="obs") are kept; the rest is other
      # people's business and series for nothing.
      - source_labels: [container_label_com_docker_compose_project]
        regex: $(_hb_yq "${HB_COMPOSE_PROJECT}")
        target_label: stack
        replacement: app
      - source_labels: [container_label_com_docker_compose_project]
        regex: $(_hb_yq "${HB_OBS_PROJECT}")
        target_label: stack
        replacement: obs
      - source_labels: [stack]
        regex: app|obs
        action: keep
      # Compose's labels become short ones the dashboards and rules use. Both
      # app colours are service="app"; which one it is sits in color.
      - source_labels: [container_label_com_docker_compose_project]
        target_label: project
      - source_labels: [container_label_com_docker_compose_service]
        target_label: service
      - source_labels: [container_label_com_docker_compose_service]
        regex: app-(blue|green)
        target_label: color
      - source_labels: [service]
        regex: app-(blue|green)
        target_label: service
        replacement: app
      - regex: container_label_com_docker_compose_(project|service)
        action: labeldrop
      # cAdvisor also reports cgroups that are not containers (id="/", the
      # Docker VM's own slices). Only named containers are kept.
      - source_labels: [name]
        regex: ""
        action: drop

  # Both disks, and deploy state, from state-probe (labelled disk="host"|"docker").
  - job_name: node
    static_configs:
      - targets: ["node-exporter:9100"]

  # --- The gateway and the tunnel -----------------------------------------------
  - job_name: nginx
    static_configs:
      - targets: ["nginx-exporter:9113"]

  - job_name: tunnel
    static_configs:
      - targets: ["host.docker.internal:${HB_TUNNEL_METRICS_PORT}"]
EOF
  if hb_is_on "${HB_REDIS}"; then
    cat <<EOF

  - job_name: redis
    static_configs:
      - targets: ["redis-exporter:9121"]
EOF
  fi
  if [[ -n "${HB_APP_METRICS_PATH}" ]]; then
    cat <<EOF

  # --- The app's own metrics, through the gateway's admin port (never public).
  - job_name: app
    metrics_path: $(_hb_yq "${HB_APP_METRICS_PATH}")
    static_configs:
      - targets: ["host.docker.internal:${HB_ADMIN_PORT}"]
    relabel_configs:
      - target_label: instance
        replacement: app
EOF
  fi
  cat <<EOF

  # --- Probes through blackbox. \`probe\` names each one for rules and panels.
  - job_name: probe-http
    scrape_interval: 30s
    metrics_path: /probe
    static_configs:
      # What users reach: Cloudflare -> tunnel -> gateway -> app.
      - targets: [$(_hb_yq "https://${HB_SERVER_NAME}${HB_HEALTH_PATH}")]
        labels: { probe: public_health, module: http_health }
      # The origin, bypassing Cloudflare: readiness on the admin port.
      - targets: [$(_hb_yq "http://host.docker.internal:${HB_ADMIN_PORT}${HB_READY_PATH}")]
        labels: { probe: origin_ready, module: http_ready }
      # The tunnel connector itself.
      - targets: ["http://host.docker.internal:${HB_TUNNEL_METRICS_PORT}/ready"]
        labels: { probe: tunnel_ready, module: http_2xx }
EOF
  local u
  for u in ${HB_OBS_PROBE_URLS}; do
    cat <<EOF
      - targets: [$(_hb_yq "${u}")]
        labels: { probe: external, module: http_2xx }
EOF
  done
  cat <<'EOF'
    relabel_configs:
      - source_labels: [module]
        target_label: __param_module
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__address__]
        target_label: instance
      - target_label: __address__
        replacement: blackbox:9115

  # --- The observability stack watching itself ----------------------------------
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]
  - job_name: alertmanager
    static_configs:
      - targets: ["alertmanager:9093"]
  - job_name: loki
    static_configs:
      - targets: ["loki:3100"]
  # Also carries the log-derived counters (hb_log_*), see alloy/config.alloy.
  - job_name: alloy
    static_configs:
      - targets: ["alloy:12345"]
  - job_name: grafana
    static_configs:
      - targets: ["grafana:3000"]
  - job_name: blackbox
    static_configs:
      - targets: ["blackbox:9115"]
EOF
}

_hb_obs_blackbox_yml() {
  cat <<EOF
# Rendered by hb obs. Do not edit: rewritten by hb obs up.
# A probe passes only on the status (and body) named here, so "the gateway
# answered something" is not "up".
modules:
  # HB_HEALTH_PATH through Cloudflare: 2xx over TLS.
  http_health:
    prober: http
    timeout: 10s
    http:
      method: GET
      preferred_ip_protocol: ip4
      fail_if_not_ssl: true
      headers:
        User-Agent: Heisenberg-Observability/1.0 (blackbox)

  # HB_READY_PATH on the admin port: what a deploy waits for, 2xx$([[ -n "${HB_READY_MATCH}" ]] && printf ' and HB_READY_MATCH').
  http_ready:
    prober: http
    timeout: 10s
    http:
      method: GET
      preferred_ip_protocol: ip4
EOF
  if [[ -n "${HB_READY_MATCH}" ]]; then
    printf '      fail_if_body_not_matches_regexp: [%s]\n' "$(_hb_obs_ysq "${HB_READY_MATCH}")"
  fi
  cat <<'EOF'
      headers:
        User-Agent: Heisenberg-Observability/1.0 (blackbox)

  http_2xx:
    prober: http
    timeout: 10s
    http:
      method: GET
      preferred_ip_protocol: ip4
      follow_redirects: true
      headers:
        User-Agent: Heisenberg-Observability/1.0 (blackbox)
EOF
}

_hb_obs_telegram_receiver() {
  if hb_obs_telegram_on; then
    cat <<EOF
    telegram_configs:
      - bot_token_file: /run/secrets/alertmanager/telegram_bot_token
        chat_id: ${HB_OBS_TELEGRAM_CHAT}
        parse_mode: HTML
        disable_notifications: false
        send_resolved: true
        message: '{{ template "hb.telegram.message" . }}'
EOF
  else
    # The receiver keeps its name and routing but delivers nowhere, so alerts
    # still show in Grafana and Alertmanager until Telegram is set up.
    echo "    # No Telegram yet (TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID in HB_OBS_ENV_FILE)."
  fi
}

_hb_obs_render_config() {   # out-dir
  local out="$1" src="${_HB_OBS_SRC}" days="${HB_LOG_RETENTION_DAYS}"
  mkdir -p "${out}"/prometheus/rules "${out}"/alertmanager/templates "${out}"/loki \
    "${out}"/alloy "${out}"/blackbox "${out}"/probe "${out}"/grafana

  _hb_obs_prometheus_yml >"${out}/prometheus/prometheus.yml"
  cp "${src}"/prometheus/rules/*.yml "${out}/prometheus/rules/"
  hb_is_on "${HB_REDIS}" || rm -f "${out}/prometheus/rules/redis.yml"
  [[ -n "${HB_APP_METRICS_PATH}" ]] || rm -f "${out}/prometheus/rules/app-metrics.yml"

  hb_render_template "${src}/alertmanager/alertmanager.yml.template" "${out}/alertmanager/alertmanager.yml" \
    __TELEGRAM_RECEIVER__ "#hb-telegram-receiver"
  _hb_obs_splice "${out}/alertmanager/alertmanager.yml" "#hb-telegram-receiver" "$(_hb_obs_telegram_receiver)"
  hb_render_template "${src}/alertmanager/telegram.tmpl.template" "${out}/alertmanager/templates/telegram.tmpl" \
    __TIMEZONE__ "${HB_OBS_TIMEZONE}"

  hb_render_template "${src}/loki/loki.yml.template" "${out}/loki/loki.yml" \
    __RETENTION_HOURS__ "$((days * 24))" \
    __OBS_RETENTION_HOURS__ "$(($(_hb_obs_min "${days}" 31) * 24))" \
    __REJECT_OLD_HOURS__ "$(($(_hb_obs_min "${days}" 30) * 24))"

  # The crash pattern lands in an Alloy string, so \ and " are escaped.
  local crash="${HB_CRASH_PATTERN//\\/\\\\}"
  crash="${crash//\"/\\\"}"
  hb_render_template "${src}/alloy/config.alloy.template" "${out}/alloy/config.alloy" \
    __APP_PROJECT__ "${HB_COMPOSE_PROJECT}" \
    __OBS_PROJECT__ "${HB_OBS_PROJECT}" \
    __CRASH_PATTERN__ "${crash}"

  _hb_obs_blackbox_yml >"${out}/blackbox/blackbox.yml"
  install -m 755 "${src}/probe/state-probe.sh" "${out}/probe/state-probe.sh"
  cp -R "${src}/grafana/provisioning" "${src}/grafana/dashboards" "${out}/grafana/"
  hb_is_on "${HB_REDIS}" || rm -f "${out}/grafana/dashboards/redis.json"
  [[ -n "${HB_APP_METRICS_PATH}" ]] || rm -f "${out}/grafana/dashboards/app.json"
  return 0
}

# Secrets are readable by each container's own uid, which differs per image and
# is not this account, so files are 644 -- inside secrets/, which is 700, inside
# HB_RENDERED, which is 700: no other account on the machine can reach them. Each
# service mounts only its own directory.
_hb_obs_render_secrets() {   # out-dir
  local out="$1"
  mkdir -p "${out}/alertmanager" "${out}/grafana"
  chmod 700 "${out}"
  chmod 755 "${out}/alertmanager" "${out}/grafana"
  if hb_obs_telegram_on; then
    printf '%s' "${HB_OBS_TELEGRAM_TOKEN}" >"${out}/alertmanager/telegram_bot_token"
  fi
  printf '%s' "${HB_OBS_GRAFANA_PASSWORD}" >"${out}/grafana/admin_password"
  if hb_is_on "${HB_REDIS}"; then
    # The app stack's own password, read from its env file so it is never
    # typed or stored twice. Validated hex, so it needs no JSON escaping.
    local password
    password="$(hb_env_get "${HB_ENV_FILE}" REDIS_PASSWORD || true)"
    [[ "${password}" =~ ^[A-Fa-f0-9]{32,}$ ]] || \
      hb_fail "HB_REDIS=on needs REDIS_PASSWORD (32+ hex characters) in ${HB_ENV_FILE}; redis-exporter logs in with it"
    mkdir -p "${out}/redis-exporter"
    chmod 755 "${out}/redis-exporter"
    printf '{"redis://redis:6379":"%s"}' "${password}" >"${out}/redis-exporter/passwords.json"
  fi
  find "${out}" -type f -exec chmod 644 {} +
}

# node-exporter serves state-probe's textfile everywhere. On Linux it also
# reports the host itself -- CPU, memory, load and pressure stall -- from the
# host's /proc and /sys, mounted read-only: containers share the host's kernel,
# so those files ARE the machine. On macOS the same files would describe Docker
# Desktop's VM, not the Mac, and a dashboard reading them as the Mac's would
# mislead, so there it serves the textfile alone.
#
# No filesystem collector on either: disks come from state-probe's df, labelled
# disk="host"|"docker", which the rules and dashboards group by; a second,
# unlabelled set of node_filesystem_* series would land in those groups. Hence
# no / mount (--path.rootfs) either. /proc is the host's own procfs instance,
# so no pid: host is needed to read it.
_hb_obs_node_exporter() {
  cat <<EOF
  node-exporter:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_NODE_EXPORTER}")
    user: "65534:65534"
    command:
      - --collector.disable-defaults
      - --collector.textfile
      - --collector.textfile.directory=/textfile
EOF
  if hb_is_linux; then
    cat <<'EOF'
      - --collector.cpu
      - --collector.meminfo
      - --collector.loadavg
      - --collector.pressure
      - --collector.vmstat
      - --path.procfs=/host/proc
      - --path.sysfs=/host/sys
    volumes:
      - node_textfile:/textfile:ro
      - /proc:/host/proc:ro
      - /sys:/host/sys:ro
EOF
  else
    cat <<'EOF'
    volumes:
      - node_textfile:/textfile:ro
EOF
  fi
}

_hb_obs_compose_yml() {
  local dir="${HB_OBS_DIR}" redis=0
  hb_is_on "${HB_REDIS}" && redis=1
  cat <<EOF
# Rendered by hb obs from heisenberg.json. Do not edit: rewritten by hb obs up.
#
# Metrics, logs, dashboards and alerts for ${HB_APP_NAME}, as a compose project of
# its own beside ${HB_COMPOSE_PROJECT}. Nothing here is on the request path.
#
#   Prometheus    scrapes everything below every 15-30s, keeps ${HB_METRICS_RETENTION_DAYS} days (${HB_METRICS_RETENTION_SIZE} cap)
#   Alertmanager  turns firing rules into one Telegram message per incident
#   Loki          stores the containers' logs for ${HB_LOG_RETENTION_DAYS} days, gzip-compressed
#   Alloy         ships those logs to Loki and counts log lines for Prometheus
#   Grafana       dashboards, provisioned from Heisenberg's observability/grafana
#   exporters     cAdvisor (containers), state-probe + node (disks, deploy state),
#                 nginx, blackbox (HTTP probes)$( ((redis)) && printf ', redis')
#
# THE SECURITY PROPERTIES THIS FILE KEEPS
#   1. Only Grafana, Prometheus and Alertmanager publish, and only on 127.0.0.1.
#   2. Nothing joins the app's edge network; the gateway's admin port and the
#      tunnel's metrics are reached through the host's loopback. Only
#      redis-exporter joins the app's internal network, to reach Redis.
#   3. No container mounts the Docker socket except docker-socket-proxy, which
#      answers read-only GETs and refuses everything else.
#   4. Every container: pinned by digest, read-only root filesystem, every
#      capability dropped, no-new-privileges, memory/CPU/pid limits.
name: $(_hb_yq "${HB_OBS_PROJECT}")

x-hardening: &hardening
  restart: unless-stopped
  init: true
  read_only: true
  cap_drop: [ALL]
  security_opt:
    - no-new-privileges:true
  logging:
    driver: json-file
    options: { max-size: "10m", max-file: "3" }

services:
  # --- Metrics database and alert evaluator --------------------------------------
  prometheus:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_PROMETHEUS}")
    user: "65534:65534"
    command:
      - --config.file=/etc/prometheus/prometheus.yml
      - --storage.tsdb.path=/prometheus
      - $(_hb_yq "--storage.tsdb.retention.time=${HB_METRICS_RETENTION_DAYS}d")
      # The size cap is the backstop that keeps the Docker VM's disk safe.
      - $(_hb_yq "--storage.tsdb.retention.size=${HB_METRICS_RETENTION_SIZE}")
      # hb obs up posts /-/reload here after re-rendering the rules.
      - --web.enable-lifecycle
      - --web.listen-address=:9090
    volumes:
      - $(_hb_yq "${dir}/config/prometheus:/etc/prometheus:ro")
      - prometheus_data:/prometheus
    ports:
      - "127.0.0.1:${HB_PROMETHEUS_PORT}:9090"
    # obs: the exporters. obs_egress: host.docker.internal, for the gateway's
    # admin port and cloudflared's metrics on the host's loopback.
    networks: [obs, obs_egress]
    extra_hosts: ["host.docker.internal:host-gateway"]
    mem_limit: 512m
    cpus: 1.0
    pids_limit: 128

  alertmanager:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_ALERTMANAGER}")
    user: "65534:65534"
    command:
      - --config.file=/etc/alertmanager/alertmanager.yml
      - --storage.path=/alertmanager
      - --web.listen-address=:9093
      # A single instance: no gossip port, no peers.
      - --cluster.listen-address=
    volumes:
      - $(_hb_yq "${dir}/config/alertmanager:/etc/alertmanager:ro")
      # A directory, never a single file: a re-render replaces the file (new
      # inode), and a single-file bind mount keeps showing the old one.
      - $(_hb_yq "${dir}/secrets/alertmanager:/run/secrets/alertmanager:ro")
      - alertmanager_data:/alertmanager
    ports:
      - "127.0.0.1:${HB_ALERTMANAGER_PORT}:9093"
    # obs_egress: api.telegram.org.
    networks: [obs, obs_egress]
    mem_limit: 64m
    cpus: 0.25
    pids_limit: 64

  # --- Logs: Loki stores, Alloy ships ---------------------------------------------
  loki:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_LOKI}")
    user: "10001:10001"
    command: ["-config.file=/etc/loki/loki.yml"]
    volumes:
      - $(_hb_yq "${dir}/config/loki:/etc/loki:ro")
      - loki_data:/loki
    tmpfs:
      - /tmp:size=64m
    # No ports. Grafana and Alloy reach it as loki:3100.
    networks: [obs]
    mem_limit: 512m
    cpus: 1.0
    pids_limit: 128

  alloy:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_ALLOY}")
    # The image's own unprivileged user, which owns its data volume. It reads
    # container logs through the socket proxy, never the socket, and the
    # launchd agents' logs are world-readable.
    user: "473:473"
    command:
      - run
      - /etc/alloy/config.alloy
      - --storage.path=/var/lib/alloy/data
      - --server.http.listen-addr=0.0.0.0:12345
      - --disable-reporting
    volumes:
      - $(_hb_yq "${dir}/config/alloy:/etc/alloy:ro")
      # The tunnel, watcher and governor agents log here, on the host.
      - $(_hb_yq "${HB_LOG_DIR}:/host-logs:ro")
      - alloy_data:/var/lib/alloy/data
    tmpfs:
      - /tmp:size=32m
    networks: [obs]
    depends_on: [loki, docker-socket-proxy]
    mem_limit: 256m
    cpus: 0.5
    pids_limit: 128

  # --- Dashboards -------------------------------------------------------------------
  grafana:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_GRAFANA}")
    user: "472:0"
    environment:
      GF_PATHS_PROVISIONING: /etc/grafana/provisioning
      GF_SECURITY_ADMIN_USER: admin
      GF_SECURITY_ADMIN_PASSWORD__FILE: /run/secrets/grafana/admin_password
      GF_SECURITY_DISABLE_GRAVATAR: "true"
      GF_SECURITY_COOKIE_SAMESITE: strict
      GF_USERS_ALLOW_SIGN_UP: "false"
      GF_AUTH_ANONYMOUS_ENABLED: "false"
      # No phoning home, no update checks, no plugin downloads.
      GF_ANALYTICS_REPORTING_ENABLED: "false"
      GF_ANALYTICS_CHECK_FOR_UPDATES: "false"
      GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES: "false"
      GF_PLUGINS_PLUGIN_ADMIN_ENABLED: "false"
      GF_PLUGINS_PREINSTALL_DISABLED: "true"
      GF_NEWS_NEWS_FEED_ENABLED: "false"
      GF_LOG_MODE: console
      GF_LOG_LEVEL: warn
      GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH: /var/lib/grafana/dashboards/overview.json
    volumes:
      - $(_hb_yq "${dir}/config/grafana/provisioning:/etc/grafana/provisioning:ro")
      - $(_hb_yq "${dir}/config/grafana/dashboards:/var/lib/grafana/dashboards:ro")
      - $(_hb_yq "${dir}/secrets/grafana:/run/secrets/grafana:ro")
      - grafana_data:/var/lib/grafana
    tmpfs:
      - /tmp:size=32m
    ports:
      - "127.0.0.1:${HB_GRAFANA_PORT}:3000"
    # obs_egress only because Docker publishes no port for a container whose
    # sole network is internal. Its outbound features are all off above.
    networks: [obs, obs_egress]
    depends_on: [prometheus, loki]
    mem_limit: 256m
    cpus: 0.5
    pids_limit: 128

  # --- Exporters. None publishes a port; Prometheus scrapes them on obs. ------------

  # The only holder of the Docker socket. Read-only: GET on containers (list,
  # inspect, logs), networks, info, version and events. POST is off, so nothing
  # behind it can start, stop, exec into or delete a container.
  docker-socket-proxy:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_SOCKET_PROXY}")
    # root, to open the root-owned socket; no capabilities beyond that.
    environment:
      CONTAINERS: 1
      # Alloy's discovery lists networks to label targets. GET only.
      NETWORKS: 1
      INFO: 1
      VERSION: 1
      EVENTS: 1
      PING: 1
      POST: 0
      LOG_LEVEL: warning
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    tmpfs:
      - /tmp:size=8m
      - /run:size=8m
    networks: [obs]
    mem_limit: 64m
    cpus: 0.25
    pids_limit: 64

  # Per-container CPU, memory, OOM kills and restarts.
  cadvisor:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_CADVISOR}")
    command:
      - --docker=tcp://docker-socket-proxy:2375
      - --docker_only=true
      - --housekeeping_interval=15s
      - --store_container_labels=false
      - --whitelisted_container_labels=com.docker.compose.project,com.docker.compose.service
      # Only what the dashboards and rules read; the rest is series for nothing.
      # No network: on Docker Desktop cAdvisor reads it from each container's
      # /proc/<pid>/net, which needs the host pid namespace -- not granted.
      - --enable_metrics=cpu,memory,oom_event,process
    volumes:
      - /sys:/sys:ro
      # Includes every container's configuration, and so the app's environment
      # variables: the price of per-container metrics. cAdvisor publishes
      # nothing, has no route out, and only Prometheus talks to it.
      - /var/lib/docker:/var/lib/docker:ro
      # On Docker Desktop's containerd image store, cAdvisor cannot register
      # its Docker integration without containerd's socket (without it, it saw
      # only the VM's root cgroup). That socket is as powerful as Docker's,
      # read-only or not, which is why cAdvisor alone holds it, on the internal
      # network, with no port. Names and labels still come through the proxy.
      - /run/containerd/containerd.sock:/run/containerd/containerd.sock:ro
    networks: [obs]
    depends_on: [docker-socket-proxy]
    mem_limit: 192m
    cpus: 0.5
    pids_limit: 64

  # Free space on the host's disk and Docker's disk, and what hb deploy,
  # rollback and pause left in HB_STATE, every 30s, as a textfile node-exporter
  # serves. See observability/probe/state-probe.sh for why df and not
  # node_exporter's own filesystem collector.
  state-probe:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_NODE_EXPORTER}")
    # root over its own volume only (Docker creates it root-owned); no
    # capabilities, no network, nothing else mounted writable.
    user: "0:0"
    entrypoint: ["/bin/sh", "/probe/state-probe.sh"]
    volumes:
      - node_textfile:/textfile
      - $(_hb_yq "${dir}/config/probe:/probe:ro")
      - $(_hb_yq "${HB_STATE}:/hb-state:ro")
    network_mode: none
    mem_limit: 16m
    cpus: 0.1
    pids_limit: 16

$(_hb_obs_node_exporter)
    networks: [obs]
    depends_on: [state-probe]
    mem_limit: 48m
    cpus: 0.25
    pids_limit: 32

  # nginx's stub_status, from the gateway's admin port on the host's loopback.
  nginx-exporter:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_NGINX_EXPORTER}")
    user: "1001:1001"
    command:
      - $(_hb_yq "--nginx.scrape-uri=http://host.docker.internal:${HB_ADMIN_PORT}/nginx-status")
    networks: [obs, obs_egress]
    extra_hosts: ["host.docker.internal:host-gateway"]
    mem_limit: 32m
    cpus: 0.25
    pids_limit: 32

  # Probes from outside the process: the public URL through Cloudflare, the
  # origin's readiness, the tunnel, and HB_OBS_PROBE_URLS.
  blackbox:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_BLACKBOX}")
    user: "65534:65534"
    command: ["--config.file=/etc/blackbox/blackbox.yml"]
    volumes:
      - $(_hb_yq "${dir}/config/blackbox:/etc/blackbox:ro")
    networks: [obs, obs_egress]
    extra_hosts: ["host.docker.internal:host-gateway"]
    mem_limit: 64m
    cpus: 0.25
    pids_limit: 32
EOF
  if ((redis)); then
    cat <<EOF

  # Joins the app's internal network -- the only container here that does -- to
  # reach redis:6379. Read-only INFO scrapes; publishes nothing.
  redis-exporter:
    <<: *hardening
    image: $(_hb_yq "${HB_OBS_IMAGE_REDIS_EXPORTER}")
    user: "59000:59000"
    command:
      - --redis.addr=redis://redis:6379
      # The password is in a file, so it is in neither this file nor
      # \`docker inspect\`.
      - --redis.password-file=/run/secrets/redis-exporter/passwords.json
      # CONFIG is renamed away in the stack's redis.conf; maxmemory comes from INFO.
      - --include-config-metrics=false
    volumes:
      - $(_hb_yq "${dir}/secrets/redis-exporter:/run/secrets/redis-exporter:ro")
    networks: [obs, app_internal]
    mem_limit: 48m
    cpus: 0.25
    pids_limit: 32
EOF
  fi
  cat <<EOF

networks:
  # No route out: Loki, Alloy and most exporters talk only to each other.
  obs:
    driver: bridge
    internal: true
  # A route out, for those that need one: Prometheus and the nginx exporter
  # (host.docker.internal), blackbox (public probes), Alertmanager (Telegram),
  # and Grafana (a published port needs a non-internal network).
  obs_egress:
    driver: bridge
EOF
  if ((redis)); then
    cat <<EOF
  # The app stack's Redis network, joined by redis-exporter alone.
  app_internal:
    external: true
    name: $(_hb_yq "${HB_COMPOSE_PROJECT}_internal")
EOF
  fi
  cat <<'EOF'

volumes:
  prometheus_data:
  alertmanager_data:
  loki_data:
  alloy_data:
  grafana_data:
  node_textfile:
EOF
}

# Renders the whole stack into $HB_OBS_DIR.
hb_obs_render() {
  local dir="${HB_OBS_DIR}" next="${HB_OBS_DIR}.next"
  hb_obs_load_env
  mkdir -p "${HB_RENDERED}"
  chmod 700 "${HB_RENDERED}"
  rm -rf "${next}"
  mkdir -p "${next}"
  chmod 700 "${next}"
  _hb_obs_render_config "${next}/config"
  chmod 700 "${next}/config"
  _hb_obs_render_secrets "${next}/secrets"
  _hb_obs_compose_yml >"${next}/compose.yml"
  # Into the existing tree, never by swapping directories: the containers
  # bind-mount these directories, and a mount keeps pointing at the inode it
  # was given -- a renamed-away directory -- not at whatever now has its name.
  mkdir -p "${dir}"
  _hb_obs_mirror "${next}" "${dir}"
  rm -rf "${next}"
}

# Makes DEST hold exactly what SRC holds, in place: what rsync -a --delete
# --checksum did, without rsync, which minimal Linux installs lack.
#   * Directories are created or kept, never replaced, so every bind mount of
#     one keeps seeing it; their modes follow SRC (secrets/ stays 700).
#   * A file is rewritten only when its content differs, through a temporary
#     copy renamed over it, so a reader sees the old file or the new, never
#     half of one. Its mode follows SRC either way.
#   * What SRC no longer has is removed: a feature turned off (Redis, the app's
#     metrics) must not leave its rules, dashboards or password behind.
# Names are rendered by hb itself, but are still passed NUL-separated.
_hb_obs_same() {   # a b: same content (cmp is in diffutils, not on every install)
  [[ -f "$2" ]] || return 1
  if hb_have cmp; then cmp -s "$1" "$2"; else [[ "$(hb_sha256 "$1")" == "$(hb_sha256 "$2")" ]]; fi
}

_hb_obs_mirror() {   # src dest
  local src="$1" dest="$2" rel f
  while IFS= read -r -d '' rel; do
    rel="${rel#"${src}"}"; rel="${rel#/}"
    [[ -n "${rel}" ]] || continue
    if [[ -d "${src}/${rel}" ]]; then
      [[ -d "${dest}/${rel}" ]] || { rm -rf "${dest:?}/${rel}"; mkdir -p "${dest}/${rel}"; }
      chmod "$(hb_file_mode "${src}/${rel}")" "${dest}/${rel}"
    else
      f="${dest}/${rel}"
      [[ ! -d "${f}" ]] || rm -rf "${f}"
      if ! _hb_obs_same "${src}/${rel}" "${f}"; then
        cp -p "${src}/${rel}" "${f}.hb-new"
        mv -f "${f}.hb-new" "${f}"
      fi
      chmod "$(hb_file_mode "${src}/${rel}")" "${f}"
    fi
  done < <(find "${src}" -print0)
  # Deepest first, so a directory is emptied before it is looked at.
  while IFS= read -r -d '' rel; do
    rel="${rel#"${dest}"}"; rel="${rel#/}"
    [[ -n "${rel}" ]] || continue
    [[ -e "${src}/${rel}" ]] || rm -rf "${dest:?}/${rel}"
  done < <(find "${dest}" -depth -print0)
  chmod "$(hb_file_mode "${src}")" "${dest}"
}

# --- Validation ------------------------------------------------------------------------
# Every rendered config is checked with the very binary the stack runs, in a
# throwaway container with no network: a config that would crash-loop a
# container, or an alert rule that no longer fires when it should, fails here
# instead of on the running stack.

_hb_obs_tool() {   # description command...
  local what="$1" out
  shift
  if ! out="$("$@" 2>&1)"; then
    printf '%s\n' "${out}" | tail -30 | hb_indent >&2
    hb_fail "${what}: rejected"
  fi
  hb_info "ok  ${what}"
}

hb_obs_check() {
  local c="${HB_OBS_DIR}/config" run=("${HB_DOCKER_BIN}" run --rm --network none)
  _hb_obs_tool "Prometheus config and rules (promtool check config)" \
    "${run[@]}" -v "${c}/prometheus:/etc/prometheus:ro" --entrypoint /bin/promtool "${HB_OBS_IMAGE_PROMETHEUS}" \
    check config /etc/prometheus/prometheus.yml
  _hb_obs_tool "alert rule unit tests (promtool test rules)" \
    "${run[@]}" -v "${_HB_OBS_SRC}/prometheus:/p:ro" -w /p/tests --entrypoint /bin/promtool "${HB_OBS_IMAGE_PROMETHEUS}" \
    test rules alerts.test.yml
  _hb_obs_tool "Alertmanager config and templates (amtool check-config)" \
    "${run[@]}" -v "${c}/alertmanager:/etc/alertmanager:ro" --entrypoint /bin/amtool "${HB_OBS_IMAGE_ALERTMANAGER}" \
    check-config /etc/alertmanager/alertmanager.yml
  _hb_obs_tool "Loki config (loki -verify-config)" \
    "${run[@]}" --tmpfs /loki -v "${c}/loki:/etc/loki:ro" "${HB_OBS_IMAGE_LOKI}" \
    -config.file=/etc/loki/loki.yml -verify-config
  _hb_obs_tool "Alloy config (alloy validate)" \
    "${run[@]}" -v "${c}/alloy:/etc/alloy:ro" "${HB_OBS_IMAGE_ALLOY}" validate /etc/alloy/config.alloy
  # `alloy validate` checks the syntax only. A stage that cannot be built (a
  # selector Alloy's parser refuses, a regex RE2 refuses) fails when Alloy
  # loads the config, and then Alloy crash-loops. So load it for real, with no
  # network: still running after 10 seconds means it loaded.
  _hb_obs_tool "Alloy loads it (alloy run, 10s)" \
    "${run[@]}" -v "${c}/alloy:/etc/alloy:ro" --tmpfs /var/lib/alloy/data --entrypoint /bin/sh "${HB_OBS_IMAGE_ALLOY}" \
    -c 'timeout 10 alloy run /etc/alloy/config.alloy --storage.path=/var/lib/alloy/data --disable-reporting \
          --server.http.listen-addr=127.0.0.1:12345; [ $? -eq 124 ]'
  _hb_obs_tool "blackbox modules (blackbox_exporter --config.check)" \
    "${run[@]}" -v "${c}/blackbox:/etc/blackbox:ro" "${HB_OBS_IMAGE_BLACKBOX}" \
    --config.file=/etc/blackbox/blackbox.yml --config.check
  _hb_obs_tool "compose file (docker compose config)" hb_obs_compose config --quiet
}

# --- Lifecycle -------------------------------------------------------------------------

hb_obs_running() { [[ -n "$(hb_obs_compose ps -q prometheus 2>/dev/null)" ]]; }

_hb_obs_wait_ready() {   # name url
  local i
  # Grafana's first start runs its database migrations: a few minutes.
  for ((i = 0; i < 150; i++)); do
    if curl -fsS -o /dev/null --max-time 2 "$2" 2>/dev/null; then
      hb_info "$1 ready"
      return 0
    fi
    sleep 2
  done
  hb_fail "$1 did not become ready at $2; see: hb obs logs $1"
}

# Configs are bind-mounted, so a re-render changes the files but not what a
# running process has loaded. Prometheus and Alertmanager reload in place; the
# others read their config only at start. Grafana re-reads dashboards itself.
_hb_obs_apply() {
  curl -fsS -o /dev/null -X POST "http://127.0.0.1:${HB_PROMETHEUS_PORT}/-/reload" && hb_info "prometheus reloaded"
  curl -fsS -o /dev/null -X POST "http://127.0.0.1:${HB_ALERTMANAGER_PORT}/-/reload" && hb_info "alertmanager reloaded"
  hb_obs_compose restart loki alloy blackbox state-probe >/dev/null 2>&1 && hb_info "loki, alloy, blackbox and state-probe restarted"
  return 0
}

hb_obs_up() {
  hb_require_docker
  hb_step "Rendering the observability stack"
  hb_obs_render
  hb_obs_telegram_on || hb_warn "Telegram is not set up: alerts fire, but go nowhere. See: hb obs init"
  hb_step "Checking it with the pinned binaries"
  hb_obs_check
  if hb_is_on "${HB_REDIS}"; then
    "${HB_DOCKER_BIN}" network inspect "${HB_COMPOSE_PROJECT}_internal" >/dev/null 2>&1 || \
      hb_fail "network ${HB_COMPOSE_PROJECT}_internal not found: the app stack is not up, and redis-exporter joins its network. Deploy first."
  fi
  # Compose would create missing bind-mount sources as empty root-owned
  # directories; these must be ours.
  mkdir -p "${HB_STATE}" "${HB_LOG_DIR}"

  hb_step "Starting ${HB_OBS_PROJECT}"
  hb_obs_compose up -d --remove-orphans 2>&1 | hb_indent
  _hb_obs_wait_ready prometheus "http://127.0.0.1:${HB_PROMETHEUS_PORT}/-/ready"
  _hb_obs_wait_ready alertmanager "http://127.0.0.1:${HB_ALERTMANAGER_PORT}/-/ready"
  _hb_obs_wait_ready grafana "http://127.0.0.1:${HB_GRAFANA_PORT}/api/health"
  _hb_obs_apply
}

# Volumes are kept: they hold the metrics and logs. `down -v` would delete them.
hb_obs_down() {
  hb_require_docker
  [[ -f "${HB_OBS_DIR}/compose.yml" ]] || { hb_info "the observability stack was never rendered; nothing to stop"; return 0; }
  hb_obs_compose down --remove-orphans 2>&1 | hb_indent
}

# Prometheus' federation endpoint answers in the plain text format, so the
# targets and alerts can be read without a JSON parser.
_hb_obs_federate() {   # selector
  curl -fsS --max-time 5 -G "http://127.0.0.1:${HB_PROMETHEUS_PORT}/federate" --data-urlencode "match[]=$1" 2>/dev/null
}

_hb_obs_label() {   # name: the value of that label in the series line on stdin
  sed -n "s/.*[{,]$1=\"\\([^\"]*\\)\".*/\\1/p"
}

hb_obs_status() {
  local line value series
  hb_step "Containers"
  if [[ ! -f "${HB_OBS_DIR}/compose.yml" ]]; then
    hb_info "not rendered yet (hb obs up)"
    return 1
  fi
  hb_obs_compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}' 2>&1 | hb_indent

  hb_step "Scrape targets"
  if ! series="$(_hb_obs_federate 'up')"; then
    hb_warn "Prometheus is not answering on 127.0.0.1:${HB_PROMETHEUS_PORT}"
    return 1
  fi
  while IFS= read -r line; do
    [[ "${line}" == up\{* ]] || continue
    value="$(awk '{ print $2 }' <<<"${line}")"
    printf '    %-4s  %s\n' "$([[ "${value}" == "1" ]] && echo up || echo DOWN)" "$(_hb_obs_label job <<<"${line}")"
  done <<<"${series}" | sort -u
  series="$(_hb_obs_federate 'probe_success')" || series=""
  while IFS= read -r line; do
    [[ "${line}" == probe_success\{* ]] || continue
    value="$(awk '{ print $2 }' <<<"${line}")"
    printf '    %-4s  probe %s (%s)\n' "$([[ "${value}" == "1" ]] && echo up || echo DOWN)" \
      "$(_hb_obs_label probe <<<"${line}")" "$(_hb_obs_label instance <<<"${line}")"
  done <<<"${series}"

  hb_step "Firing alerts (silenced and inhibited ones included)"
  series="$(_hb_obs_federate 'ALERTS{alertstate="firing"}')" || series=""
  if ! grep -q '^ALERTS{' <<<"${series}"; then
    hb_info "none"
  else
    while IFS= read -r line; do
      [[ "${line}" == ALERTS\{* ]] || continue
      printf '    %-8s %s\n' "$(_hb_obs_label severity <<<"${line}")" "$(_hb_obs_label alertname <<<"${line}")"
    done <<<"${series}" | sort -u
  fi
  hb_hint "Grafana: http://127.0.0.1:${HB_GRAFANA_PORT} (admin; the password is in ${HB_OBS_ENV_FILE})"
}

# Posts one alert straight to Alertmanager. It goes through the real route,
# grouping and Telegram template, then resolves itself after five minutes.
hb_obs_test_alert() {
  local now ends
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  ends="$(date -u -v+5M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+5 min' +%Y-%m-%dT%H:%M:%SZ)"
  curl -fsS -o /dev/null --max-time 10 -X POST -H 'Content-Type: application/json' \
    "http://127.0.0.1:${HB_ALERTMANAGER_PORT}/api/v2/alerts" \
    --data "[{\"labels\":{\"alertname\":\"TestAlert\",\"severity\":\"warning\",\"incident\":\"test\",\"app\":\"${HB_APP_NAME}\"},
      \"annotations\":{\"summary\":\"Test alert from hb obs test-alert\",\"description\":\"If this reached you, alerting works end to end.\",\"first_response\":\"Nothing to do; it resolves in 5 minutes.\"},
      \"startsAt\":\"${now}\",\"endsAt\":\"${ends}\"}]" \
    || hb_fail "Alertmanager is not answering on 127.0.0.1:${HB_ALERTMANAGER_PORT} (hb obs up)"
}
