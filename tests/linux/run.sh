#!/bin/bash
# Runs the offline suites on Linux, in a Debian container, from a Mac or any
# machine with Docker. The checkout is copied in, so nothing on the host
# changes.
#
#   tests/linux/run.sh                  all suites
#   tests/linux/run.sh config doctor    only these
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IMAGE="hb-linux-tests:local"
docker build -q -t "${IMAGE}" "${ROOT}/tests/linux" >/dev/null
exec docker run --rm -e HB_TEST_FILTER="${HB_TEST_FILTER:-}" -v "${ROOT}:/src:ro" "${IMAGE}" bash -c '
  set -e
  tar -C /src --exclude=./dashboard/node_modules --exclude=./.git -cf - . | tar -C "$HOME" -xf - --one-top-level=hb
  cd "$HOME/hb" && exec bash tests/run.sh "$@"' _ "$@"
