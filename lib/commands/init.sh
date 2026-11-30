# hb-command: init
# hb-summary: Create heisenberg.env and the secrets file for an app
# hb-config:  none
# hb-usage:   hb init [--name NAME] [--domain HOST] [--git URL] [--branch B] [--port N] [--redis] [--yes] [--force]
# hb-help:    Run it in your app's repository. It writes ./heisenberg.env (safe to
# hb-help:    commit) and ~/.heisenberg/<name>/app.env (secrets, mode 600, never
# hb-help:    in git). Anything not given as an option is asked for, unless
# hb-help:    --yes is passed or there is no terminal, in which case defaults are
# hb-help:    used: the folder name, the git remote, branch main, port 3000.
# hb-help:
# hb-help:    An existing heisenberg.env is never overwritten without --force, and an
# hb-help:    existing app.env never at all.

_init_slug() {
  printf '%s' "$1" | tr '[:upper:]_ .' '[:lower:]---' | tr -cd 'a-z0-9-' \
    | sed -e 's/--*/-/g' -e 's/^-//' -e 's/-$//' | cut -c1-32
}

# A value as a single-quoted shell word, so heisenberg.env (which is sourced)
# reads it back literally whatever characters it holds.
_init_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Asks unless the value is already set or we must not ask.
_init_ask() {   # varname prompt default
  local __name="$1" __prompt="$2" __default="$3" __reply=""
  if [[ -n "${!__name}" ]]; then return 0; fi
  if [[ "${INIT_YES}" == "1" || ! -t 0 ]]; then
    printf -v "${__name}" '%s' "${__default}"
    return 0
  fi
  read -r -p "    ${__prompt}${__default:+ [${__default}]}: " __reply || true
  printf -v "${__name}" '%s' "${__reply:-${__default}}"
}

cmd_init() {
  local name="" domain="" git_url="" branch="" port="" redis="off" force=0
  INIT_YES=0
  while (($#)); do
    case "$1" in
      --name)   name="${2:-}"; shift 2 ;;
      --domain) domain="${2:-}"; shift 2 ;;
      --git)    git_url="${2:-}"; shift 2 ;;
      --branch) branch="${2:-}"; shift 2 ;;
      --port)   port="${2:-}"; shift 2 ;;
      --redis)  redis="on"; shift ;;
      --yes|-y) INIT_YES=1; shift ;;
      --force)  force=1; shift ;;
      *) hb_fail "unknown option: $1 (see: hb help init)" ;;
    esac
  done

  local target="${PWD}/heisenberg.env"
  if [[ -f "${target}" && "${force}" != "1" ]]; then
    hb_fail "${target} already exists. Pass --force to replace it (app.env is never touched)."
  fi

  local default_git=""
  default_git="$(git -C "${PWD}" remote get-url origin 2>/dev/null || true)"

  hb_step "Setting up Heisenberg in ${PWD}"
  _init_ask name    "App name (lowercase, dashes)" "$(_init_slug "$(basename "${PWD}")")"
  _init_ask domain  "Public hostname for the API" "api.example.com"
  _init_ask git_url "Repository production deploys from" "${default_git}"
  _init_ask branch  "Branch to deploy" "main"
  _init_ask port    "Port your app listens on inside its container" "3000"

  # Validate with the real rules before writing anything.
  (
    HB_APP_NAME="${name}" HB_SERVER_NAME="${domain}" HB_APP_PORT="${port}" \
    HB_GIT_URL="${git_url}" HB_BRANCH="${branch}" HB_REDIS="${redis}"
    export HB_APP_NAME HB_SERVER_NAME HB_APP_PORT HB_GIT_URL HB_BRANCH HB_REDIS
    hb_load_config ""
    hb_require_valid_config
  )

  hb_render_template "${HB_HOME}/templates/heisenberg.env.template" "${target}" \
    __APP_NAME__ "${name}" __SERVER_NAME__ "${domain}" __APP_PORT__ "${port}" \
    __GIT_URL__ "$(_init_quote "${git_url}")" __BRANCH__ "${branch}" __REDIS__ "${redis}"
  hb_info "wrote ${target}"

  # Resolve the paths this app will use, from the file just written.
  HB_APP_NAME="" HB_ROOT="" HB_ENV_FILE="" HB_STATE="" HB_RENDERED=""
  hb_load_config "${target}"

  mkdir -p "${HB_ROOT}" "${HB_STATE}" "${HB_RENDERED}" "${HB_LOG_DIR}"
  chmod 700 "${HB_ROOT}"

  if [[ -e "${HB_ENV_FILE}" ]]; then
    hb_info "kept the existing ${HB_ENV_FILE}"
  else
    hb_require_bin openssl
    (
      umask 077
      hb_render_template "${HB_HOME}/templates/app.env.template" "${HB_ENV_FILE}" \
        __APP_NAME__ "${name}" __REDIS_PASSWORD__ "$(openssl rand -hex 32)"
    )
    chmod 600 "${HB_ENV_FILE}"
    hb_info "wrote ${HB_ENV_FILE} (mode 600): put your app's secrets here"
  fi

  hb_step "Next"
  hb_hint "1. Add your app's variables to ${HB_ENV_FILE}"
  hb_hint "2. hb doctor        -- check this Mac is ready"
  hb_hint "3. hb tunnel setup  -- connect ${domain} to this Mac through Cloudflare"
  hb_hint "4. hb deploy        -- build and ship ${branch}"
}
