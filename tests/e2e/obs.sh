#!/bin/bash
# ==============================================================================
# End-to-end: the observability stack on real Docker, on this Mac.
# ==============================================================================
# Stands up a stand-in app stack from the real renderer (hb render: the real
# gateway config, the real compose file, Redis on), with a fake app that serves
# readiness and metrics and writes log lines of every shape. Then `hb obs up`,
# and checks the claims the stack makes: every config validates with the
# pinned binaries, only loopback is published, the gateway's admin port and
# stub_status are reachable through the Mac's loopback and admitted by its
# HB_SUBNET allow-list, the app's metrics are scraped, Redis is exported, log
# lines are labelled and counted (levels, crashes, gateway status classes),
# deploy state becomes metrics, the dashboards are provisioned, and alerts
# reach Alertmanager.
#
# Isolation: compose projects hb-obstest (app) and hb-obstest-obs, ports
# 13000/19090/19093 (UIs) and 18190-18192 (gateway, admin, a tunnel that is
# not there), subnet 10.231.77.0/24, state under a temp dir. It pulls no
# image (every one is pinned, and must already be present), and on exit it
# removes everything it created, and only that.
#
#   tests/e2e/obs.sh
# ==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HB="${ROOT}/bin/hb"
T="$(mktemp -d "${TMPDIR:-/tmp}/hb-obs-e2e.XXXXXX")"
export HB_NO_COLOR=1
PASS=0; FAIL=0
APP_PROJECT=hb-obstest
OBS_PROJECT=hb-obstest-obs

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
check() { local d="$1"; shift; if "$@"; then ok "${d}"; else bad "${d}"; fi; }

# Retries a check for up to $2 seconds: scrapes, discovery and the probe loop
# all run on 15-30 second clocks.
eventually() {   # description seconds command...
  local d="$1" s="$2" i
  shift 2
  for ((i = 0; i < s; i += 5)); do
    if "$@" >/dev/null 2>&1; then ok "${d}"; return 0; fi
    sleep 5
  done
  bad "${d} (waited ${s}s)"
}

app_compose() {
  COMPOSE_PROFILES=blue,green HB_TAG_BLUE=standin HB_TAG_GREEN=standin \
    docker compose -p "${APP_PROJECT}" -f "${T}/root/config/compose.yml" -f "${T}/standin.yml" "$@"
}

cleanup() {
  say "Cleaning up"
  if [[ -f "${T}/root/config/observability/compose.yml" ]]; then
    docker compose -p "${OBS_PROJECT}" -f "${T}/root/config/observability/compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  if [[ -f "${T}/root/config/compose.yml" ]]; then
    app_compose down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  rm -rf "${T}"
  echo "  removed ${OBS_PROJECT}, ${APP_PROJECT}, their volumes and networks, and ${T}"
}
trap cleanup EXIT
trap "exit 130" INT TERM

docker info >/dev/null 2>&1 || { echo "Docker is not running"; exit 2; }
# lsof on macOS, ss on Linux.
port_busy() {
  if command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
  else [[ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]]; fi
}
for p in 13000 19090 19093 18190 18191 18192; do
  if port_busy "${p}"; then echo "port ${p} is busy"; exit 2; fi
done
for project in "${APP_PROJECT}" "${OBS_PROJECT}"; do
  if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=${project}")" ]]; then
    echo "compose project ${project} already exists; remove it first"; exit 2
  fi
done

say "Setting up a stand-in app stack"
mkdir -p "${T}/src" "${T}/root/state/incidents/pending" "${T}/root/state/failed-releases" "${T}/logs" "${T}/standin"
cd "${T}/src"
cat >heisenberg.json <<CONF
{
  "name": "obstest",
  "domain": "obstest.example.com",
  "app": { "port": 3000, "readyMatch": "\\"status\\":\\"UP\\"", "metricsPath": "/metrics" },
  "paths": { "root": "${T}/root", "logDir": "${T}/logs" },
  "ports": { "gateway": 18190, "admin": 18191, "tunnelMetrics": 18192, "grafana": 13000, "prometheus": 19090, "alertmanager": 19093 },
  "network": { "subnet": "10.231.77.0/24" },
  "redis": { "enabled": true },
  "observability": { "logRetentionDays": 7, "metricsRetentionDays": 7, "metricsRetentionSize": "1GB", "timezone": "Europe/Berlin" }
}
CONF
( umask 077; printf 'REDIS_PASSWORD=%s\n' "$(openssl rand -hex 32)" >"${T}/root/app.env" )

# What a few deploys and one failed release would have left behind.
echo "abc123def456" >"${T}/root/state/current-tag"
echo "blue" >"${T}/root/state/active-color"
date -u +%Y-%m-%dT%H:%M:%SZ >"${T}/root/state/deployed-at"
echo "health" >"${T}/root/state/failed-releases/0123456789ab"
echo "# report" >"${T}/root/state/incidents/20261201T000000Z-health-0123456789ab.md"
echo "[2026-12-01T00:00:00Z] up to date (abc123def456)" >"${T}/logs/watch.log"
echo "[2026-12-01T00:00:01Z] deploying abc123def456" >>"${T}/logs/watch.log"

"${HB}" render >"${T}/render.log" 2>&1 || { echo "hb render failed:"; cat "${T}/render.log"; exit 1; }

# The fake app: nginx for readiness, health, metrics and a 500, plus a loop
# that writes JSON lines (pino's numeric levels), plain-text lines, and one
# crash line.
cat >"${T}/standin/nginx.conf" <<'NGINX'
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events {}
http {
  access_log off;
  server {
    listen 3000;
    location = /health  { default_type application/json; return 200 '{"status":"UP"}'; }
    location = /ready   { default_type application/json; return 200 '{"status":"UP"}'; }
    location = /metrics { default_type text/plain; return 200 "# TYPE process_resident_memory_bytes gauge\nprocess_resident_memory_bytes 12345678\n# TYPE standin_requests_total counter\nstandin_requests_total 42\n"; }
    location = /boom    { return 500; }
    location /          { default_type application/json; return 200 '{"ok":true}'; }
  }
}
NGINX
cat >"${T}/standin/app.sh" <<'APP'
#!/bin/sh
nginx -c /standin/nginx.conf
i=0
while :; do
  echo '{"level":30,"time":1,"msg":"request handled"}'
  echo '{"level":50,"time":1,"msg":"database timeout"}'
  echo '2026-12-01T10:00:00Z ERROR plain text failure'
  echo 'WARN something odd'
  [ "$i" -eq 0 ] && echo 'FATAL out of cheese'
  i=$((i + 1))
  sleep 5
done
APP
NGINX_IMAGE="$(sed -n 's/^HB_NGINX_IMAGE="\${HB_NGINX_IMAGE:-\(.*\)}"$/\1/p' "${ROOT}/lib/defaults.env")"
cat >"${T}/standin.yml" <<YML
services:
  app-blue:
    image: "${NGINX_IMAGE}"
    entrypoint: ["/bin/sh", "/standin/app.sh"]
    read_only: false
    cap_add: [CHOWN, SETGID, SETUID, DAC_OVERRIDE]
    volumes:
      - "${T}/standin:/standin:ro"
YML
if ! app_compose up -d app-blue redis nginx >"${T}/standin-up.log" 2>&1; then
  echo "starting the stand-in stack failed:"; cat "${T}/standin-up.log"; exit 1
fi
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$@" 2>/dev/null || echo 000; }
eventually "the stand-in app is ready behind the real gateway" 60 \
  bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18191/ready)\" = 200 ]"

say "1. Rendering and validation"
check "hb obs init creates the secrets file" "${HB}" obs init
check "the secrets file is mode 600" test "$(stat -c %a "${T}/root/observability.env" 2>/dev/null || stat -f %Lp "${T}/root/observability.env")" = 600
check "hb obs render --check validates every config with the pinned binaries" bash -c "'${HB}' obs render --check >'${T}/check.log' 2>&1"
for stage in "promtool check config" "promtool test rules" "amtool check-config" "loki -verify-config" "alloy validate" "alloy run" "config.check" "docker compose config"; do
  check "  stage: ${stage}" grep -q "ok .*${stage}" "${T}/check.log"
done
BROKEN="${T}/broken"
mkdir -p "${BROKEN}"
printf 'groups:\n  - name: x\n    rules:\n      - alert: Broken\n        expr: sum(\n' >"${BROKEN}/broken.yml"
PROM_IMAGE="$(sed -n 's/^HB_OBS_IMAGE_PROMETHEUS="\(.*\)"$/\1/p' "${ROOT}/lib/obs.sh")"
check "promtool rejects a broken rule (the validation can fail)" \
  bash -c "! docker run --rm --network none -v '${BROKEN}:/b:ro' --entrypoint /bin/promtool '${PROM_IMAGE}' check rules /b/broken.yml >/dev/null 2>&1"

say "2. hb obs up"
check "hb obs up starts the stack" bash -c "'${HB}' obs up >'${T}/up.log' 2>&1 || { cat '${T}/up.log'; exit 1; }"
published() {
  local c
  for c in $(docker ps -q --filter "label=com.docker.compose.project=${OBS_PROJECT}"); do docker port "${c}"; done
}
check "only three ports are published" test "$(published | wc -l | tr -d ' ')" = 3
check "every published port is on 127.0.0.1" test "$(published | grep -vc '127.0.0.1:' || true)" = 0
check "Grafana answers on loopback" test "$(code http://127.0.0.1:13000/api/health)" = 200
check "no observability container joins the app's edge network" \
  bash -c "! docker network inspect ${APP_PROJECT}_edge -f '{{range .Containers}}{{.Name}} {{end}}' | grep -q '${OBS_PROJECT}'"
check "redis-exporter alone joins the app's internal network" \
  test "$(docker network inspect ${APP_PROJECT}_internal -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | grep -c "${OBS_PROJECT}")" = 1

say "3. What Prometheus sees"
q() { curl -fsS --max-time 5 -G http://127.0.0.1:19090/api/v1/query --data-urlencode "query=$1"; }
has() { q "$1" | grep -q '"result":\[{'; }
value_is() { q "$1" | grep -q "\"value\":\[[0-9.]*,\"$2\"\]"; }
export -f q has value_is
for job in cadvisor node nginx redis app alloy loki grafana prometheus alertmanager blackbox; do
  eventually "target ${job} is up" 120 value_is "up{job=\"${job}\"}" 1
done
eventually "the tunnel target is down (nothing listens there)" 60 value_is 'up{job="tunnel"}' 0
eventually "nginx stub_status through the Mac's loopback, admitted by HB_SUBNET" 60 value_is 'nginx_up' 1
eventually "origin readiness probe passes, body match included" 90 value_is 'probe_success{probe="origin_ready"}' 1
eventually "the app's own metrics are scraped through the admin port" 60 value_is 'standin_requests_total' 42
eventually "Redis is exported" 60 value_is 'redis_up' 1
eventually "app containers are labelled stack=app, service=app, color=blue" 90 \
  has 'container_memory_working_set_bytes{stack="app",service="app",color="blue"}'
eventually "the observability stack's own containers are stack=obs" 60 has 'container_memory_working_set_bytes{stack="obs",service="prometheus"}'
check "no other project's containers are kept" \
  bash -c "! q 'count by (project) (container_memory_working_set_bytes)' | grep -o '\"project\":\"[^\"]*\"' | grep -v -e '\"${APP_PROJECT}\"' -e '\"${OBS_PROJECT}\"'"
eventually "deploy state: the live release" 90 has 'hb_release_info{tag="abc123def456",color="blue"}'
check "deploy state: one failed release, one incident report" bash -c "value_is hb_failed_releases 1 && value_is hb_incident_reports 1"
check "both disks are measured" bash -c "has 'node_filesystem_avail_bytes{disk=\"host\"}' && has 'node_filesystem_avail_bytes{disk=\"docker\"}'"

say "4. Logs"
for i in 1 2 3 4 5; do code -H 'Host: obstest.example.com' http://127.0.0.1:18190/ >/dev/null; done
for i in 1 2; do code -H 'Host: obstest.example.com' http://127.0.0.1:18190/boom >/dev/null; done
eventually "JSON levels are read (pino's 50 is error)" 120 has 'hb_log_lines_total{service="app",level="error"}'
eventually "plain-text levels are read" 30 has 'hb_log_lines_total{service="app",level="warn"}'
eventually "a crash line is counted" 30 has 'hb_log_crash_lines_total{service="app"}'
eventually "the crash fires AppCrashLogged on its first occurrence" 90 has 'ALERTS{alertname="AppCrashLogged"}'
eventually "the gateway's access log is counted by status class" 90 \
  bash -c "has 'hb_log_nginx_responses_total{status_class=\"2xx\"}' && has 'hb_log_nginx_responses_total{status_class=\"5xx\"}'"
PW="$(sed -n 's/^GRAFANA_ADMIN_PASSWORD=//p' "${T}/root/observability.env")"
loki() { curl -fsS --max-time 5 -u "admin:${PW}" -G "http://127.0.0.1:13000/api/datasources/proxy/uid/loki/loki/api/v1/$1" "${@:2}"; }
export -f loki
export PW
eventually "Loki holds the app's lines with low-cardinality labels" 60 \
  bash -c "loki 'label/service/values' | grep -q '\"app\"' && loki 'label/level/values' | grep -q '\"error\"'"
eventually "the watcher's log is shipped, its heartbeat dropped" 60 \
  bash -c "loki query_range --data-urlencode 'query={service=\"watch\"}' | grep -q deploying && ! loki query_range --data-urlencode 'query={service=\"watch\"}' | grep -q 'up to date'"

say "5. Grafana and Alertmanager"
check "all dashboards are provisioned" \
  test "$(curl -fsS -u "admin:${PW}" 'http://127.0.0.1:13000/api/search?tag=heisenberg' | grep -o '"uid":"hb-' | wc -l | tr -d ' ')" = 8
check "hb obs test-alert reaches Alertmanager" "${HB}" obs test-alert
check "the test alert is active in Alertmanager" bash -c "curl -fsS http://127.0.0.1:19093/api/v2/alerts | grep -q TestAlert"
touch "${T}/root/state/offline"
eventually "hb pause's marker becomes PlannedDowntime" 120 has 'ALERTS{alertname="PlannedDowntime",alertstate="firing"}'
check "hb obs status runs" bash -c "'${HB}' obs status >'${T}/status.log' 2>&1"
check "  and lists the targets" grep -q 'up    cadvisor' "${T}/status.log"

say "6. hb obs down keeps the data"
check "hb obs down stops the stack" "${HB}" obs down
check "no container is left" test -z "$(docker ps -aq --filter "label=com.docker.compose.project=${OBS_PROJECT}")"
check "the metrics and logs volumes are kept" bash -c "docker volume ls -q | grep -q '^${OBS_PROJECT}_prometheus_data$' && docker volume ls -q | grep -q '^${OBS_PROJECT}_loki_data$'"
check "the app stack was never touched" test "$(code http://127.0.0.1:18191/ready)" = 200

echo
echo "${PASS} passed, ${FAIL} failed"
((FAIL == 0))
