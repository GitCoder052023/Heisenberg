# Rendering the runtime stack: compose file, gateway, Redis, guard.
# shellcheck shell=bash
#
# Everything is rendered into $HB_RENDERED (mode 700) from the templates under
# stack/ and the settings. Docker mounts the rendered files read-only. Nothing
# here starts or stops anything; lib/deploy.sh does that.

# --- Colours and state ------------------------------------------------------------
# The app runs as one of two interchangeable services, app-blue and app-green.
# One serves; the other is where the next release is proved before it gets any
# traffic. Which one is live is a file, so every command agrees.
hb_active_color() {
  local c=""
  [[ -f "${HB_STATE}/active-color" ]] && c="$(tr -d '[:space:]' <"${HB_STATE}/active-color")"
  case "${c}" in blue|green) echo "${c}" ;; *) echo "blue" ;; esac
}
hb_idle_color()     { [[ "$(hb_active_color)" == "blue" ]] && echo "green" || echo "blue"; }
hb_color_service()  { echo "app-$1"; }
hb_color_upstream() { echo "app-$1:${HB_APP_PORT}"; }
hb_color_tag()      { local f="${HB_STATE}/tag-$1"; [[ -f "${f}" ]] && tr -d '[:space:]' <"${f}" || echo ""; }
hb_set_color_tag()  { mkdir -p "${HB_STATE}"; printf '%s\n' "$2" >"${HB_STATE}/tag-$1"; }
hb_set_active_color() { mkdir -p "${HB_STATE}"; printf '%s\n' "$1" >"${HB_STATE}/active-color"; }

# --- Helpers ----------------------------------------------------------------------
# A YAML double-quoted scalar. '$' is doubled because compose interpolates
# ${...} everywhere in the file, and a literal value must stay literal.
_hb_yq() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  v="${v//\$/\$\$}"
  printf '"%s"' "${v}"
}

# --- Gateway --------------------------------------------------------------------------
# Writes $HB_RENDERED/nginx/{nginx.conf,proxy.conf,servers/app.conf} with the
# upstream pointed at $1 (host:port inside the compose network).
hb_render_gateway() {
  local upstream="$1" out="${HB_RENDERED}/nginx"
  mkdir -p "${out}/servers"

  local method_map="" m
  for m in ${HB_ALLOWED_METHODS}; do
    method_map+="$(printf '        %-8s 0;' "${m}")"$'\n'
  done
  method_map="${method_map%$'\n'}"

  hb_render_template "${HB_HOME}/stack/nginx/nginx.conf.template" "${out}/nginx.conf" \
    __TRUSTED_PEER_CIDR__ "${HB_SUBNET}" \
    __MAX_BODY__ "${HB_MAX_BODY}" \
    __RATE__ "${HB_RATE}" \
    __HOOK_RATE__ "${HB_HOOK_RATE}" \
    __UPSTREAM__ "${upstream}" \
    __METHOD_MAP__ "__HB_METHOD_MAP_PLACEHOLDER"
  # Multi-line values cannot go through sed; splice the method map in with awk.
  # (awk -v cannot carry newlines on BSD awk; ENVIRON can.)
  HB_METHOD_MAP="${method_map}" awk '{ if ($0 == "__HB_METHOD_MAP_PLACEHOLDER") print ENVIRON["HB_METHOD_MAP"]; else print }' \
    "${out}/nginx.conf" >"${out}/nginx.conf.tmp"
  mv "${out}/nginx.conf.tmp" "${out}/nginx.conf"

  cp "${HB_HOME}/stack/nginx/proxy.conf" "${out}/proxy.conf"
  _hb_render_servers >"${out}/servers/app.conf"
}

_hb_json_404() {
  printf "        default_type application/json;\n        return 404 '{\"error\":\"not_found\"}';\n"
}

_hb_render_servers() {
  local app_limit="limit_req zone=hb_app burst=${HB_BURST} nodelay;"
  local hook_limit="limit_req zone=hb_hook burst=${HB_HOOK_BURST} nodelay;"
  local p

  cat <<EOF
# Rendered by hb. Do not edit: rewritten on every deploy.

# Any Host header that is not ours: close the connection without a response.
# Scanners probing by IP or by a guessed name learn nothing.
server {
    listen      8080 default_server;
    server_name _;
    access_log  off;
    return      444;
}

server {
    listen      8080;
    server_name ${HB_SERVER_NAME};

    limit_conn  hb_conn ${HB_CONN_LIMIT};

    # Security headers, on every response including errors ('always').
EOF
  if hb_is_on "${HB_HSTS}"; then
    echo '    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;'
  fi
  cat <<EOF
    add_header X-Content-Type-Options       "nosniff"     always;
    add_header X-Frame-Options              "DENY"        always;
    add_header Referrer-Policy              "no-referrer" always;
    add_header Content-Security-Policy      "${HB_CSP}" always;
    add_header Cross-Origin-Resource-Policy "same-site"   always;
    add_header Permissions-Policy           "accelerometer=(), camera=(), geolocation=(), gyroscope=(), magnetometer=(), microphone=(), payment=(), usb=()" always;
    proxy_hide_header X-Powered-By;

    # Cloudflare tells us the scheme the client used; plain http goes to https.
    if (\$http_x_forwarded_proto = "http") {
        return 301 https://\$host\$request_uri;
    }

    if (\$hb_bad_method) {
        return 405;
    }

EOF
  if [[ -n "${HB_SECURITY_CONTACT}" ]]; then
    cat <<EOF
    location = /.well-known/security.txt {
        default_type text/plain;
        return 200 "Contact: mailto:${HB_SECURITY_CONTACT}\nPreferred-Languages: en\nCanonical: https://${HB_SERVER_NAME}/.well-known/security.txt\n";
    }

EOF
  fi
  cat <<'EOF'
    # Dotfiles (.env, .git) and the paths vulnerability scanners try first.
    location ~ /\. {
        access_log off;
        return 444;
    }
    location ~* (?:^/(?:wp-|xmlrpc|phpmyadmin|pma|adminer|cgi-bin|vendor/)|\.(?:php|asp|aspx|jsp|cgi|sh|sql|bak|old|swp|env)$) {
        access_log off;
        return 444;
    }

EOF
  # A prefix blocks itself and everything under it, but not a longer word:
  # /admin blocks /admin and /admin/x, not /administrators. Case-insensitive,
  # because the app's router may not be.
  for p in ${HB_BLOCKED_PREFIXES}; do
    p="${p%/}"
    printf '    # Blocked at the edge (HB_BLOCKED_PREFIXES).\n'
    printf '    location ~* ^%s(?:/|$) {\n        access_log off;\n' "${p//./\\.}"
    _hb_json_404
    printf '    }\n\n'
  done

  # Readiness and metrics are for the admin port only.
  printf '    location = %s {\n        access_log off;\n' "${HB_READY_PATH}"
  _hb_json_404
  printf '    }\n\n'
  if [[ -n "${HB_APP_METRICS_PATH}" ]]; then
    printf '    location = %s {\n        access_log off;\n' "${HB_APP_METRICS_PATH}"
    _hb_json_404
    printf '    }\n\n'
  fi

  # Liveness is public and cheap; it is how the outside world tells we are up.
  cat <<EOF
    location = ${HB_HEALTH_PATH} {
        ${app_limit}
        access_log off;
        proxy_pass http://hb_app;
        include    /etc/nginx/heisenberg/proxy.conf;
    }

EOF
  for p in ${HB_HOOK_PATHS}; do
    cat <<EOF
    # Webhook (HB_HOOK_PATHS): its own, stricter rate.
    location = ${p} {
        ${hook_limit}
        proxy_pass http://hb_app;
        include    /etc/nginx/heisenberg/proxy.conf;
    }

EOF
  done
  cat <<EOF
    location / {
        ${app_limit}
        proxy_pass http://hb_app;
        include    /etc/nginx/heisenberg/proxy.conf;
    }
}

# Admin port: readiness, metrics and nginx counters. Published on 127.0.0.1
# only, and allowed from the compose network (for the observability stack).
server {
    listen      8081;
    server_name localhost;
    allow       ${HB_SUBNET};
    allow       127.0.0.1;
    deny        all;

    location = ${HB_READY_PATH} {
        access_log off;
        proxy_pass http://hb_app;
        include    /etc/nginx/heisenberg/proxy.conf;
    }
    location = ${HB_HEALTH_PATH} {
        access_log off;
        proxy_pass http://hb_app;
        include    /etc/nginx/heisenberg/proxy.conf;
    }
EOF
  if [[ -n "${HB_APP_METRICS_PATH}" ]]; then
    cat <<EOF
    location = ${HB_APP_METRICS_PATH} {
        access_log off;
        proxy_pass http://hb_app;
        include    /etc/nginx/heisenberg/proxy.conf;
    }
EOF
  fi
  cat <<'EOF'
    location = /nginx-status {
        access_log off;
        stub_status;
    }
    location / {
        return 404;
    }
}
EOF
}

# --- Redis ----------------------------------------------------------------------------
hb_render_redis() {
  local password
  password="$(hb_env_get "${HB_ENV_FILE}" REDIS_PASSWORD || true)"
  [[ "${password}" =~ ^[A-Fa-f0-9]{32,}$ ]] || \
    hb_fail "HB_REDIS=on needs REDIS_PASSWORD (32+ hex characters) in ${HB_ENV_FILE}. Generate one: openssl rand -hex 32"
  (
    umask 077
    hb_render_template "${HB_HOME}/stack/redis/redis.conf.template" "${HB_RENDERED}/redis.conf" \
      __MAX_MEMORY__ "${HB_REDIS_MAX_MEMORY}" __EVICTION__ "${HB_REDIS_EVICTION}" __PASSWORD__ "${password}"
  )
  chmod 600 "${HB_RENDERED}/redis.conf"
}

# --- Guard ----------------------------------------------------------------------------
# The in-container half of the env policy. Installed only when HB_APP_COMMAND
# is set, because overriding the entrypoint discards the image's own CMD.
hb_render_guard() {
  mkdir -p "${HB_RENDERED}/guard"
  install -m 644 "${HB_HOME}/stack/guard/hb-guard.sh" "${HB_RENDERED}/guard/hb-guard.sh"
  if [[ -f "${HB_POLICY_FILE}" ]]; then
    install -m 644 "${HB_POLICY_FILE}" "${HB_RENDERED}/guard/policy.env"
  else
    : >"${HB_RENDERED}/guard/policy.env"
  fi
}

# --- Compose ----------------------------------------------------------------------------
hb_render_compose() {
  local f="${HB_RENDERED}/compose.yml" redis=0 guard=0
  hb_is_on "${HB_REDIS}" && redis=1
  [[ -n "${HB_APP_COMMAND}" ]] && guard=1

  {
    cat <<EOF
# Rendered by hb from heisenberg.env. Do not edit: rewritten on every deploy.
# The image tag each colour runs comes from the environment at run time
# (HB_TAG_BLUE / HB_TAG_GREEN), read from state by lib/deploy.sh.
name: $(_hb_yq "${HB_COMPOSE_PROJECT}")

# Both colours are this one definition, so the hardening below cannot hold for
# the colour you looked at and not for the one that happens to be live.
x-app: &app
  restart: unless-stopped
  init: true
  env_file:
    - $(_hb_yq "${HB_ENV_FILE}")
  environment:
    HB_APP_NAME: $(_hb_yq "${HB_APP_NAME}")
EOF
    if ((redis)); then
      cat <<EOF
    REDIS_HOST: "redis"
    REDIS_PORT: "6379"
    REDIS_URL: "redis://redis:6379"
EOF
    fi
    if ((guard)); then
      cat <<EOF
  entrypoint: ["/bin/sh", "/opt/heisenberg/guard/hb-guard.sh"]
  command: $(_hb_yq "${HB_APP_COMMAND}")
EOF
    fi
    cat <<EOF
  volumes:
    - $(_hb_yq "${HB_STATE}/budget:/run/heisenberg/budget:ro")
EOF
    ((guard)) && echo "    - $(_hb_yq "${HB_RENDERED}/guard:/opt/heisenberg/guard:ro")"
    cat <<EOF
  networks:
    - edge
    - internal
EOF
    if ((redis)); then
      cat <<EOF
  depends_on:
    redis:
      condition: service_healthy
EOF
    fi
    [[ -n "${HB_APP_USER}" ]] && echo "  user: $(_hb_yq "${HB_APP_USER}")"
    if hb_is_on "${HB_APP_READ_ONLY}"; then
      cat <<EOF
  read_only: true
  tmpfs:
    - $(_hb_yq "/tmp:size=${HB_APP_TMPFS_SIZE}")
EOF
    fi
    cat <<EOF
  cap_drop: [ALL]
  security_opt:
    - no-new-privileges:true
  mem_limit: $(_hb_yq "${HB_APP_MEMORY}")
  cpus: ${HB_APP_CPUS}
  pids_limit: ${HB_APP_PIDS_LIMIT}
  stop_grace_period: 30s
  labels:
    ${HB_LABEL_PREFIX}.app: $(_hb_yq "${HB_APP_NAME}")
    ${HB_LABEL_PREFIX}.role: "app"
  logging:
    driver: json-file
    options: { max-size: "20m", max-file: "5" }

services:
  app-blue:
    <<: *app
    # HB_IMAGE_NAME is validated to plain image-name characters, so it needs no escaping.
    image: "${HB_IMAGE_NAME}:\${HB_TAG_BLUE:-missing}"
    profiles: [blue]

  app-green:
    <<: *app
    # HB_IMAGE_NAME is validated to plain image-name characters, so it needs no escaping.
    image: "${HB_IMAGE_NAME}:\${HB_TAG_GREEN:-missing}"
    profiles: [green]

  nginx:
    image: $(_hb_yq "${HB_NGINX_IMAGE}")
    restart: unless-stopped
    init: true
    # The only published ports in the stack, and only on loopback: cloudflared
    # dials out to Cloudflare and forwards to 127.0.0.1. Nothing listens on a
    # routable address.
    ports:
      - "127.0.0.1:${HB_GATEWAY_PORT}:8080"
      - "127.0.0.1:${HB_ADMIN_PORT}:8081"
    # The config DIRECTORY is mounted, never the single nginx.conf file: a
    # re-render replaces the file (new inode), and a single-file bind mount
    # keeps showing the container the old one, so a reload would silently
    # serve stale config. nginx is pointed at the directory copy with -c.
    command: ["nginx", "-g", "daemon off;", "-c", "/etc/nginx/heisenberg/nginx.conf"]
    volumes:
      - $(_hb_yq "${HB_RENDERED}/nginx:/etc/nginx/heisenberg:ro")
    networks:
      - edge
    cap_drop: [ALL]
    cap_add: [CHOWN, SETGID, SETUID, DAC_OVERRIDE]
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /var/cache/nginx:size=64m
      - /var/run:size=1m
      - /tmp:size=16m
    mem_limit: 256m
    cpus: 1.0
    pids_limit: 128
    healthcheck:
      test: ["CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8081/nginx-status"]
      interval: 10s
      timeout: 3s
      retries: 5
      start_period: 5s
    labels:
      ${HB_LABEL_PREFIX}.app: $(_hb_yq "${HB_APP_NAME}")
      ${HB_LABEL_PREFIX}.role: "gateway"
    logging:
      driver: json-file
      options: { max-size: "20m", max-file: "5" }
EOF
    if ((redis)); then
      cat <<EOF

  redis:
    image: $(_hb_yq "${HB_REDIS_IMAGE}")
    command: ["redis-server", "/usr/local/etc/redis/redis.conf"]
    restart: unless-stopped
    init: true
    volumes:
      - $(_hb_yq "${HB_RENDERED}/redis.conf:/usr/local/etc/redis/redis.conf:ro")
      - redis_data:/data
    # internal only: no route out, nothing published.
    networks:
      - internal
    user: "redis"
    read_only: true
    tmpfs:
      - /tmp:size=16m
    cap_drop: [ALL]
    security_opt:
      - no-new-privileges:true
    mem_limit: $(_hb_yq "${HB_REDIS_MEMORY_LIMIT}")
    cpus: 1.0
    pids_limit: 128
    healthcheck:
      test: ["CMD-SHELL", "REDISCLI_AUTH=\"\$\$(sed -n 's/^requirepass //p' /usr/local/etc/redis/redis.conf)\" redis-cli ping | grep -q PONG"]
      interval: 10s
      timeout: 3s
      retries: 5
      start_period: 5s
    labels:
      ${HB_LABEL_PREFIX}.app: $(_hb_yq "${HB_APP_NAME}")
      ${HB_LABEL_PREFIX}.role: "redis"
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
EOF
    fi
    cat <<EOF

networks:
  edge:
    driver: bridge
    ipam:
      config:
        - subnet: $(_hb_yq "${HB_SUBNET}")
  internal:
    driver: bridge
    internal: true
EOF
    if ((redis)); then
      cat <<EOF

volumes:
  redis_data:
    name: $(_hb_yq "${HB_COMPOSE_PROJECT}_redis_data")
EOF
    fi
  } >"${f}.tmp"
  mv "${f}.tmp" "${f}"
}

# --- Everything ---------------------------------------------------------------------------
# Renders the whole stack with the gateway pointed at $1 (default: the live
# colour). The budget directory must exist before compose would create it as an
# empty root-owned one.
hb_render_stack() {
  local upstream="${1:-$(hb_color_upstream "$(hb_active_color)")}"
  mkdir -p "${HB_RENDERED}" "${HB_STATE}/budget"
  chmod 700 "${HB_RENDERED}"
  hb_render_gateway "${upstream}"
  hb_is_on "${HB_REDIS}" && hb_render_redis
  [[ -n "${HB_APP_COMMAND}" ]] && hb_render_guard
  hb_render_compose
  return 0
}
