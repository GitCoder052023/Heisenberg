# Tiny assertion library. Sourced by tests/run.sh into every test file.
# shellcheck shell=bash

_hb_t_fail() { printf '      %s\n' "$@" >&2; return 1; }

assert_eq() {   # expected actual [message]
  [[ "$1" == "$2" ]] || _hb_t_fail "${3:-values differ}" "expected: $1" "actual:   $2"
}

assert_contains() {   # haystack needle [message]
  [[ "$1" == *"$2"* ]] || _hb_t_fail "${3:-missing text}" "wanted: $2" "in:     $(printf '%s' "$1" | head -c 2000)"
}

assert_not_contains() {
  [[ "$1" != *"$2"* ]] || _hb_t_fail "${3:-unexpected text}" "did not want: $2" "in:           $(printf '%s' "$1" | head -c 2000)"
}

assert_match() {   # string regex [message]
  [[ "$1" =~ $2 ]] || _hb_t_fail "${3:-no match}" "regex: $2" "in:    $1"
}

assert_file() { [[ -f "$1" ]] || _hb_t_fail "${2:-file missing}: $1"; }
assert_no_file() { [[ ! -e "$1" ]] || _hb_t_fail "${2:-file should not exist}: $1"; }

# Runs a command, capturing combined output in OUT and the status in RC.
run() {
  set +e
  OUT="$("$@" 2>&1)"
  RC=$?
  set -e
}

assert_rc() { [[ "${RC}" == "$1" ]] || _hb_t_fail "${2:-wrong exit status}" "expected rc $1, got ${RC}" "output: $(printf '%s' "${OUT}" | head -c 3000)"; }

# A directory of fake executables placed first on PATH.
#   stub docker 'echo "fake docker $*"'
stub() {
  mkdir -p "${STUBS}"
  printf '#!/bin/bash\n%s\n' "$2" >"${STUBS}/$1"
  chmod +x "${STUBS}/$1"
}

# Records every call to a stub, one line per call, in $STUBS/<name>.calls.
stub_recording() {   # name [body]
  stub "$1" "echo \"\$*\" >> \"${STUBS}/$1.calls\"
${2:-}"
}

calls() { cat "${STUBS}/$1.calls" 2>/dev/null || true; }

# A minimal valid heisenberg.json in $WORK, plus any extra settings given as
# shell assignments by variable name ("HB_REDIS=on", 'HB_APP_COMMAND="a b"').
# They go through the converter behind hb config --migrate, which keeps a value
# it cannot convert as written, so a bad one reaches the loader's own checks.
write_config() {
  {
    echo "HB_APP_NAME=demo"
    echo "HB_SERVER_NAME=api.example.com"
    echo "HB_GIT_URL=https://github.com/example/demo.git"
    printf '%s\n' "$@"
  } >"${WORK}/.settings.sh"
  local pairs=() item out
  while IFS= read -r -d '' item; do pairs+=("${item}"); done < <(
    env -i HOME="${HOME}" PATH="${PATH}" /bin/bash -c \
      'source "$1" && for v in $(compgen -v HB_); do printf "%s\0%s\0" "$v" "${!v}"; done' _ "${WORK}/.settings.sh"
  )
  out="$(/usr/bin/osascript -l JavaScript "${HB_HOME}/lib/manifest.js" from-env \
    "$(cat "${HB_HOME}/schema/heisenberg.schema.json")" "" ${pairs[@]+"${pairs[@]}"})"
  [[ "${out}" == "#ok"* ]] || { echo "write_config: ${out}" >&2; return 1; }
  tail -n +3 <<<"${out}" >"${WORK}/heisenberg.json"
  rm -f "${WORK}/.settings.sh"
}

# A heisenberg.json in $WORK, exactly as given.
write_manifest() { printf '%s\n' "$1" >"${WORK}/heisenberg.json"; }
