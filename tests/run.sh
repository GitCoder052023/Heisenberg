#!/bin/bash
# Runs the offline test suites: tests/*.test.sh, each test_* function in its own
# subshell with a fresh temporary HOME, stubs directory and working directory.
#
#   tests/run.sh                 all suites
#   tests/run.sh config doctor   only these suites
#   HB_TEST_FILTER=redis tests/run.sh   only tests whose name contains "redis"
#
# Deliberately plain bash 3.2: the suites must run on a stock Mac, and on Linux.
# A test that only makes sense on one platform calls skip_unless_macos (or
# _linux), which exits 77: reported as skipped, not passed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export HB_HOME="${ROOT}"
export HB_NO_COLOR=1 NO_COLOR=1
HB="${ROOT}/bin/hb"
export HB
# Tests swap HOME for a temporary one; keep Docker finding its CLI plugins
# (compose) and contexts in the real one.
export DOCKER_CONFIG="${DOCKER_CONFIG:-${HOME}/.docker}"

suites=()
if (($#)); then
  for s in "$@"; do suites+=("${ROOT}/tests/${s%.test.sh}.test.sh"); done
else
  for s in "${ROOT}"/tests/*.test.sh; do suites+=("${s}"); done
fi

pass=0; failed=0; skipped=0; failures=()
for suite in "${suites[@]}"; do
  [[ -f "${suite}" ]] || { echo "no such suite: ${suite}" >&2; exit 2; }
  name="$(basename "${suite}" .test.sh)"
  tests="$(grep -oE '^test_[A-Za-z0-9_]+' "${suite}" || true)"
  echo "${name}"
  for t in ${tests}; do
    if [[ -n "${HB_TEST_FILTER:-}" && "${t}" != *"${HB_TEST_FILTER}"* ]]; then continue; fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/hb-test.XXXXXX")"
    set +e
    (
      set -euo pipefail
      export HOME="${tmp}/home" STUBS="${tmp}/stubs" WORK="${tmp}/work"
      mkdir -p "${HOME}" "${STUBS}" "${WORK}"
      export PATH="${STUBS}:${PATH}"
      unset HB_CONFIG
      for v in $(env | sed -n 's/^\(HB_[A-Z0-9_]*\)=.*/\1/p'); do
        [[ "${v}" == "HB_HOME" || "${v}" == "HB_NO_COLOR" ]] || unset "${v}"
      done
      # Never ask the real Docker where containers reach the host: on a Linux
      # machine with Docker Engine that would change what tests render. Tests
      # of that path set it themselves.
      export HB_CONTAINER_HOST_IP=""
      cd "${WORK}"
      # shellcheck source=lib/assert.sh
      source "${ROOT}/tests/lib/assert.sh"
      # shellcheck disable=SC1090
      source "${suite}"
      "${t}"
    ) >"${tmp}/log" 2>&1
    rc=$?
    set -e
    if ((rc == 0)); then
      pass=$((pass + 1)); echo "  ok    ${t}"
    elif ((rc == 77)); then
      skipped=$((skipped + 1)); echo "  skip  ${t} ($(tail -1 "${tmp}/log"))"
    else
      failed=$((failed + 1)); failures+=("${name}: ${t}")
      echo "  FAIL  ${t}"; sed 's/^/        /' "${tmp}/log"
    fi
    rm -rf "${tmp}"
  done
done

echo
echo "${pass} passed, ${failed} failed, ${skipped} skipped on $(uname -s)"
if ((failed > 0)); then printf '  - %s\n' "${failures[@]}"; exit 1; fi
