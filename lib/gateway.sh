# The nginx gateway: rendering its config and moving traffic between colours.
# shellcheck shell=bash

hb_use state compose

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

    # Which colour answered. Lets a deploy confirm the cutover really happened
    # before it smoke-tests. Admin port only: never shown to the public.
    add_header  X-Heisenberg-Upstream \$upstream_addr always;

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

_hb_nginx() { hb_compose_all exec -T nginx nginx -c /etc/nginx/heisenberg/nginx.conf "$@"; }

# Moves traffic to a colour with a validated reload. If nginx refuses the new
# config, the config on disk is put back to what is serving, so the next
# restart cannot pick up a half-made change.
hb_point_gateway_at() {
  local color="$1" serving
  serving="$(hb_active_color)"
  hb_render_gateway "$(hb_color_upstream "${color}")"
  if hb_gateway_running; then
    if ! _hb_nginx -t 2>&1 | hb_indent || ! _hb_nginx -s reload 2>&1 | hb_indent; then
      hb_warn "the gateway refused the configuration for ${color}; nothing changed"
      hb_render_gateway "$(hb_color_upstream "${serving}")"
      return 1
    fi
  else
    hb_info "starting the gateway on ${color}"
    if ! hb_compose_color "${color}" up -d nginx 2>&1 | hb_indent; then
      hb_render_gateway "$(hb_color_upstream "${serving}")"
      return 1
    fi
  fi
  hb_set_active_color "${color}"
  # `nginx -s reload` returns before the old workers stop routing, so for a
  # moment requests still reach the old colour. A smoke test run in that moment
  # tests the OLD release and passes it. Wait until the gateway is really
  # sending traffic to the new colour.
  if ! hb_gateway_wait_for "${color}"; then
    hb_warn "the gateway did not start routing to ${color} within 10s"
    return 1
  fi
}

# Waits until fresh requests through the gateway reach colour $1, read from the
# X-Heisenberg-Upstream header the admin port (loopback only) adds.
hb_gateway_wait_for() {
  local color="$1" ip want got i streak=0
  ip="$("${HB_DOCKER_BIN}" inspect -f "{{with index .NetworkSettings.Networks \"${HB_COMPOSE_PROJECT}_edge\"}}{{.IPAddress}}{{end}}" \
    "$(hb_color_container "${color}")" 2>/dev/null || true)"
  [[ -n "${ip}" ]] || return 1
  want="${ip}:${HB_APP_PORT}"
  for ((i = 0; i < 100; i++)); do
    got="$(curl -sS -o /dev/null -D - --max-time 2 "http://127.0.0.1:${HB_ADMIN_PORT}${HB_HEALTH_PATH}" 2>/dev/null \
      | tr -d '\r' | sed -n 's/^[Xx]-[Hh]eisenberg-[Uu]pstream: //p' | tail -1)"
    if [[ "${got}" == "${want}" ]]; then
      streak=$((streak + 1))
      ((streak >= 3)) && return 0
    else
      streak=0
    fi
    sleep 0.1
  done
  return 1
}
