#!/bin/bash
# ==============================================================================
# End-to-end: real Docker, real builds, real gateway, on this Mac.
# ==============================================================================
# Ships the example app through hb deploy, then ships releases built to fail
# each gate on purpose and checks production never stops serving the last good
# one. Also: zero-downtime cutover under load, rollback, the watcher, and the
# gateway's edge rules.
#
# Isolation: its own compose project (hb-e2e), own ports (18090/18091), own
# subnet, own state under a temp dir, a local bare git repo as "origin". It
# removes everything it created, and only that, on exit.
#
#   tests/e2e/run.sh
# ==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HB="${ROOT}/bin/hb"
T="$(mktemp -d "${TMPDIR:-/tmp}/hb-e2e.XXXXXX")"
export HB_NO_COLOR=1
PASS=0; FAIL=0

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
check() { local d="$1"; shift; if "$@"; then ok "${d}"; else bad "${d}"; fi; }

cleanup() {
  say "Cleaning up"
  (cd "${T}/src" 2>/dev/null && "${HB}" logs all --tail 0 >/dev/null 2>&1) || true
  docker rm -f hb-e2e-probe >/dev/null 2>&1 || true
  if [[ -f "${T}/root/config/compose.yml" ]]; then
    COMPOSE_PROFILES=blue,green HB_TAG_BLUE=x HB_TAG_GREEN=x \
      docker compose -p hb-e2e -f "${T}/root/config/compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  docker images --format '{{.Repository}}:{{.Tag}}' | grep '^hb-e2e:' | xargs -n1 docker rmi -f >/dev/null 2>&1 || true
  rm -rf "${T}"
  echo "  removed the e2e stack, its images and ${T}"
}
trap cleanup EXIT

docker info >/dev/null 2>&1 || { echo "Docker is not running"; exit 2; }
# lsof on macOS, ss on Linux.
port_busy() {
  if command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
  else [[ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]]; fi
}
for p in 18090 18091; do
  if port_busy "${p}"; then echo "port ${p} is busy"; exit 2; fi
done

say "Setting up a throwaway origin and app"
git init -q --bare "${T}/origin.git"
git clone -q "${T}/origin.git" "${T}/src" 2>/dev/null
cp "${ROOT}/examples/hello-node/server.js" "${ROOT}/examples/hello-node/Dockerfile" "${T}/src/"
cd "${T}/src"
git checkout -q -b main
# The throwaway repository's own identity: a fresh CI machine has none.
git config user.name "hb e2e"
git config user.email "e2e@example.invalid"
cat >heisenberg.json <<CONF
{
  "name": "e2e",
  "domain": "api.e2e.example.com",
  "app": {
    "port": 3000,
    "readyMatch": "\\"status\\":\\"ready\\"",
    "command": "node server.js"
  },
  "source": { "git": "file://${T}/origin.git", "branch": "main" },
  "paths": { "root": "${T}/root", "logDir": "${T}/logs" },
  "ports": { "gateway": 18090, "admin": 18091 },
  "network": { "subnet": "10.214.0.0/24" },
  "resources": { "cpus": 1, "memory": "256m" },
  "deploy": {
    "readySeconds": 20, "warmupProbes": 5, "warmupSeconds": 20,
    "soakSeconds": 15, "soakProbes": 2,
    "smoke": "curl -fsS -H \\"Host: \$HB_SMOKE_HOST\\" \\"\$HB_SMOKE_URL/\\" >/dev/null"
  },
  "autoDeploy": { "settleSeconds": 0 },
  "envPolicy": {
    "require": ["NODE_ENV"],
    "forbid": { "NODE_ENV": "development" },
    "minLength": { "API_TOKEN": 16 }
  }
}
CONF
mkdir -p "${T}/root"
( umask 077; printf 'NODE_ENV=production\nAPI_TOKEN=abcdefghijklmnop\n' >"${T}/root/app.env" )

release() {   # version behaviour
  echo "$1" >version
  echo "$2" >behaviour
  git add -A && git commit -q -m "v$1 ($2)" && git push -q origin main 2>/dev/null
  git rev-parse --short=12 HEAD
}

served() {   # what version answers through the gateway, as the tunnel would ask
  curl -sS --max-time 3 -H "Host: api.e2e.example.com" http://127.0.0.1:18090/ 2>/dev/null \
    | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'
}

say "1. First deploy (nothing live before)"
V1="$(release 1 healthy)"
check "hb deploy v1 succeeds" "${HB}" deploy
check "v1 is served through the gateway" test "$(served)" = 1
check "status reports v1 live" bash -c "'${HB}' status | grep -q 'live  *${V1}'"

say "2. Zero-downtime cutover under load"
V2="$(release 2 healthy)"
: >"${T}/load.log"
( while [[ ! -f "${T}/stop-load" ]]; do
    curl -s -o /dev/null -w '%{http_code}\n' --max-time 3 -H "Host: api.e2e.example.com" http://127.0.0.1:18090/ >>"${T}/load.log" || echo 000 >>"${T}/load.log"
    sleep 0.05
  done ) &
LOAD=$!
check "hb deploy v2 succeeds" "${HB}" deploy
touch "${T}/stop-load"; wait "${LOAD}" || true
TOTAL="$(wc -l <"${T}/load.log" | tr -d ' ')"
NON200="$(grep -vc '^200$' "${T}/load.log" || true)"
echo "    ${TOTAL} requests during the deploy, ${NON200} not 200"
check "no failed request during the cutover (${TOTAL} sent)" test "${NON200}" = 0
check "v2 is served" test "$(served)" = 2

say "3. A release that never becomes ready (health gate)"
V3="$(release 3 never-ready)"
check "hb deploy v3 fails" bash -c "! '${HB}' deploy"
check "v2 is still served" test "$(served)" = 2
check "v3 is marked failed at health" grep -qx health "${T}/root/state/failed-releases/${V3}"
check "an incident report was written" bash -c "ls '${T}/root/state/incidents/'*health-${V3}.md >/dev/null"
check "the failed release is not retried without --force" bash -c "! '${HB}' deploy 2>&1 | grep -q 'Already live'"

say "4. A release that crashes after going live (soak gate)"
V4="$(release 4 crash-after-ready)"
check "hb deploy v4 fails" bash -c "! '${HB}' deploy"
check "production is back on v2" test "$(served)" = 2
check "v4 is marked failed at soak" grep -qx soak "${T}/root/state/failed-releases/${V4}"
check "the incident says it rolled back" bash -c "grep -q 'rolled back to' '${T}/root/state/incidents/'*soak-${V4}.md"

say "5. A release whose routes answer 500 (smoke gate)"
V5="$(release 5 errors-after-ready)"
check "hb deploy v5 fails" bash -c "! '${HB}' deploy"
check "production is back on v2" test "$(served)" = 2
check "v5 is marked failed at smoke" grep -qx smoke "${T}/root/state/failed-releases/${V5}"

say "6. Rollback"
check "hb rollback succeeds" "${HB}" rollback
check "v1 is served after the rollback" test "$(served)" = 1
check "v2 is marked rolled-back" grep -qx rolled-back "${T}/root/state/failed-releases/${V2}"

say "7. The watcher deploys a new push"
V6="$(release 6 healthy)"
check "hb watch runs a poll" "${HB}" watch
check "v6 is served after the poll" test "$(served)" = 6
check "the next poll is a no-op" bash -c "'${HB}' watch | grep -q 'up to date (${V6})'"

say "8. The env policy blocks a bad secrets file"
cp "${T}/root/app.env" "${T}/app.env.good"
( umask 077; printf 'NODE_ENV=development\nAPI_TOKEN=abcdefghijklmnop\n' >"${T}/root/app.env" )
V7="$(release 7 healthy)"
check "hb deploy refuses on policy" bash -c "'${HB}' deploy 2>&1 | grep -q 'fails its policy'"
check "v6 still served" test "$(served)" = 6
cp "${T}/app.env.good" "${T}/root/app.env"; chmod 600 "${T}/root/app.env"

say "9. The gateway's edge rules"
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$@" 2>/dev/null || true; }
check "unknown Host: connection closed, no response" bash -c "! curl -s --max-time 3 -H 'Host: evil.example.com' http://127.0.0.1:18090/ >/dev/null 2>&1"
check "readiness is not public (404)" test "$(code -H 'Host: api.e2e.example.com' http://127.0.0.1:18090/ready)" = 404
check "readiness on the admin port (200)" test "$(code http://127.0.0.1:18091/ready)" = 200
check "TRACE is refused (405)" test "$(code -X TRACE -H 'Host: api.e2e.example.com' http://127.0.0.1:18090/)" = 405
check "dotfiles closed (no response)" bash -c "! curl -s --max-time 3 -H 'Host: api.e2e.example.com' http://127.0.0.1:18090/.env >/dev/null 2>&1"
check "plain http is redirected to https (301)" test "$(code -H 'Host: api.e2e.example.com' -H 'X-Forwarded-Proto: http' http://127.0.0.1:18090/)" = 301
check "security headers present" bash -c "curl -sI -H 'Host: api.e2e.example.com' http://127.0.0.1:18090/ | grep -qi '^x-content-type-options: nosniff'"
published() {   # every host port mapping of the app's containers (published, not merely exposed)
  local c
  for c in $(docker ps -q --filter label=io.heisenberg.app=e2e); do docker port "${c}"; done
}
export -f published
# On Docker Engine the admin port is also bound to the bridge address
# containers reach the host at (hb_container_host_ip); nothing else may be.
HOST_IP="$(bash -c "HB_HOME='${ROOT}'; source '${ROOT}/lib/core.sh'; hb_container_host_ip")"
export HOST_IP
beyond_loopback() { published | grep -v '127\.0\.0\.1:' | { if [[ -n "${HOST_IP}" ]]; then grep -vx "8081/tcp -> ${HOST_IP}:18091"; else cat; fi; } | grep -c . || true; }
export -f beyond_loopback
EXPECTED_PORTS=2; [[ -n "${HOST_IP}" ]] && EXPECTED_PORTS=3
export EXPECTED_PORTS
check "only the gateway publishes, and only on loopback${HOST_IP:+ (admin also on ${HOST_IP})}" \
  bash -c "[ \"\$(beyond_loopback)\" = 0 ] && [ \"\$(published | wc -l | tr -d ' ')\" = \"\${EXPECTED_PORTS}\" ]"
check "the app container runs read-only" bash -c "[ \"\$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' \$(docker ps -q --filter label=io.heisenberg.app=e2e --filter label=io.heisenberg.role=app | head -1))\" = true ]"

say "10. The in-container guard"
APP="$(docker ps -q --filter label=io.heisenberg.app=e2e --filter label=io.heisenberg.role=app | head -1)"
check "the guard ran the app as its entrypoint" bash -c "docker inspect -f '{{json .Config.Entrypoint}}' ${APP} | grep -q hb-guard.sh"

echo
echo "${PASS} passed, ${FAIL} failed"
((FAIL == 0))
