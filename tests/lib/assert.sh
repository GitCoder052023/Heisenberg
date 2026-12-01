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
  out="$(manifest_js from-env "$(cat "${HB_HOME}/schema/heisenberg.schema.json")" "" ${pairs[@]+"${pairs[@]}"})"
  [[ "${out}" == "#ok"* ]] || { echo "write_config: ${out}" >&2; return 1; }
  tail -n +3 <<<"${out}" >"${WORK}/heisenberg.json"
  rm -f "${WORK}/.settings.sh"
}

# A heisenberg.json in $WORK, exactly as given.
write_manifest() { printf '%s\n' "$1" >"${WORK}/heisenberg.json"; }

# lib/manifest.js the way hb runs it on this platform: osascript on macOS
# (unless HB_JS_ENGINE=node), node elsewhere.
manifest_js() {
  if [[ "${HB_JS_ENGINE:-}" != "node" && "$(uname -s)" == "Darwin" ]]; then
    /usr/bin/osascript -l JavaScript "${HB_HOME}/lib/manifest.js" "$@"
  else
    node "${HB_HOME}/lib/manifest.js" "$@"
  fi
}

# Permission bits of a file, on either userland.
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# A checksum of stdin, on either userland.
checksum() { cksum | cut -d' ' -f1-2; }

sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# Skips the current test (exit 77) unless it runs on that platform.
skip_unless_macos() { [[ "$(uname -s)" == "Darwin" ]] || { echo "macOS only"; exit 77; }; }
skip_unless_linux() { [[ "$(uname -s)" == "Linux" ]] || { echo "Linux only"; exit 77; }; }

# A `node` (or another name) that claims a version but otherwise runs the real
# node: on Linux hb reads the manifest with node, so a stub that only answered
# the version question would break every command before the one under test.
stub_node_reporting() {   # version [name]
  local real; real="$(command -v node)"
  stub "${2:-node}" "case \"\$*\" in *process.versions.node*) echo $1 ;; *) exec '${real}' \"\$@\" ;; esac"
}
