# Rendering the runtime stack: compose file, gateway, Redis.

_render() {   # extra config lines...
  write_config "$@"
  mkdir -p "${HOME}/.heisenberg/demo"
  ( umask 077; echo "REDIS_PASSWORD=$(printf 'ab%.0s' {1..20})" >"${HOME}/.heisenberg/demo/app.env" )
  run "${HB}" render
  assert_rc 0
  COMPOSE="$(cat "${HOME}/.heisenberg/demo/config/compose.yml")"
  GATEWAY="$(cat "${HOME}/.heisenberg/demo/config/nginx/servers/app.conf")"
  NGINX="$(cat "${HOME}/.heisenberg/demo/config/nginx/nginx.conf")"
}

test_both_colours_share_one_definition() {
  _render
  assert_contains "${COMPOSE}" "x-app: &app"
  [[ "$(grep -c '<<: \*app' <<<"${COMPOSE}")" == "2" ]] || _hb_t_fail "both colours must merge the anchor"
  # A colour may set nothing but its image and profile.
  local block
  block="$(awk '/^  app-blue:/{f=1;next} /^  [a-z]/{f=0} f' <<<"${COMPOSE}" | grep -vE '^\s*(#|$)')"
  assert_eq "3" "$(wc -l <<<"${block}" | tr -d ' ')" "app-blue overrides more than image and profile: ${block}"
}

test_only_the_gateway_publishes_and_only_on_loopback() {
  _render "HB_REDIS=on"
  local published
  published="$(grep -A3 '^    ports:' <<<"${COMPOSE}" | grep -E '^\s+- ' || true)"
  assert_eq "2" "$(wc -l <<<"${published}" | tr -d ' ')"
  while IFS= read -r line; do
    assert_match "${line}" '"127\.0\.0\.1:[0-9]+:808[01]"'
  done <<<"${published}"
  [[ "$(grep -c '^    ports:' <<<"${COMPOSE}")" == "1" ]] || _hb_t_fail "only nginx may publish ports"
}

test_app_is_hardened() {
  _render
  assert_contains "${COMPOSE}" "cap_drop: [ALL]"
  assert_contains "${COMPOSE}" "no-new-privileges:true"
  assert_contains "${COMPOSE}" "read_only: true"
  assert_contains "${COMPOSE}" 'mem_limit: "1g"'
  assert_contains "${COMPOSE}" "cpus: 2"
  assert_contains "${COMPOSE}" "pids_limit: 512"
  assert_contains "${COMPOSE}" 'max-size: "20m"'
}

test_read_only_can_be_turned_off() {
  _render "HB_APP_READ_ONLY=off"
  local app; app="$(sed -n '/^x-app/,/^services:/p' <<<"${COMPOSE}")"
  assert_not_contains "${app}" "read_only: true"
}

test_image_tags_come_from_the_environment() {
  _render
  assert_contains "${COMPOSE}" 'image: "demo:${HB_TAG_BLUE:-missing}"'
  assert_contains "${COMPOSE}" 'image: "demo:${HB_TAG_GREEN:-missing}"'
}

test_subnet_is_pinned_and_trusted_by_nginx() {
  _render "HB_SUBNET=10.99.0.0/24"
  assert_contains "${COMPOSE}" 'subnet: "10.99.0.0/24"'
  assert_contains "${NGINX}" "set_real_ip_from  10.99.0.0/24;"
  assert_contains "${GATEWAY}" "allow       10.99.0.0/24;"
}

test_no_redis_by_default() {
  _render
  assert_not_contains "${COMPOSE}" "  redis:"
  assert_not_contains "${COMPOSE}" "REDIS_URL"
  assert_no_file "${HOME}/.heisenberg/demo/config/redis.conf"
}

test_redis_is_internal_only_and_passworded() {
  _render "HB_REDIS=on" "HB_REDIS_EVICTION=allkeys-lru"
  local redis; redis="$(awk '/^  redis:/{f=1} /^networks:/{f=0} f' <<<"${COMPOSE}")"
  assert_contains "${redis}" "- internal"
  assert_not_contains "${redis}" "- edge"
  assert_not_contains "${redis}" "ports:"
  assert_contains "${COMPOSE}" "condition: service_healthy"
  local conf="${HOME}/.heisenberg/demo/config/redis.conf" env="${HOME}/.heisenberg/demo/config/redis.env"
  assert_contains "$(cat "${conf}")" "maxmemory-policy allkeys-lru"
  assert_contains "$(cat "${conf}")" 'rename-command CONFIG ""'
  # The mounted config is readable by the container's redis user and holds no
  # secret; the password is in a 600 file only compose reads, on the host.
  assert_eq "644" "$(file_mode "${conf}")"
  assert_not_contains "$(cat "${conf}")" "abab"
  assert_eq "600" "$(file_mode "${env}")"
  assert_eq "REDIS_PASSWORD=$(printf 'ab%.0s' {1..20})" "$(cat "${env}")"
  assert_contains "${redis}" "${env}"
  assert_not_contains "${COMPOSE}" "abab"
  assert_not_contains "${redis}" "${env}:" "redis.env is read by compose, never mounted"
  assert_contains "${redis}" 'exec redis-server /tmp/redis.conf'
}

test_internal_network_has_no_route_out() {
  _render "HB_REDIS=on"
  assert_contains "$(sed -n '/^  internal:/,/^[a-z]/p' <<<"${COMPOSE}")" "internal: true"
}

test_redis_without_password_refuses_to_render() {
  write_config "HB_REDIS=on"
  mkdir -p "${HOME}/.heisenberg/demo"; ( umask 077; : >"${HOME}/.heisenberg/demo/app.env" )
  run "${HB}" render
  assert_rc 1
  assert_contains "${OUT}" "REDIS_PASSWORD"
}

test_guard_only_with_an_app_command() {
  _render
  assert_not_contains "${COMPOSE}" "hb-guard.sh"
  _render 'HB_APP_COMMAND="node server.js"'
  assert_contains "${COMPOSE}" 'entrypoint: ["/bin/sh", "/opt/heisenberg/guard/hb-guard.sh"]'
  assert_contains "${COMPOSE}" 'command: "node server.js"'
  assert_file "${HOME}/.heisenberg/demo/config/guard/hb-guard.sh"
}

test_dollar_signs_stay_literal_for_compose() {
  _render 'HB_APP_COMMAND="sh -c \"echo \$PATH\""'
  assert_contains "${COMPOSE}" 'command: "sh -c \"echo $$PATH\""'
}

test_user_only_when_set() {
  _render
  assert_not_contains "${COMPOSE}" "  user:"
  _render "HB_APP_USER=node"
  assert_contains "${COMPOSE}" '  user: "node"'
}

test_rendered_dir_is_private() {
  _render
  assert_eq "700" "$(file_mode "${HOME}/.heisenberg/demo/config")"
}

test_nothing_left_unrendered() {
  _render "HB_REDIS=on" 'HB_APP_COMMAND="x"' "HB_HOOK_PATHS=/h" "HB_BLOCKED_PREFIXES=/a" "HB_SECURITY_CONTACT=s@example.com"
  local left
  left="$(grep -rnE '__[A-Z][A-Z0-9_]*__|__HB_' "${HOME}/.heisenberg/demo/config" || true)"
  assert_eq "" "${left}"
}

test_gateway_closes_unknown_hosts() {
  _render
  assert_contains "${GATEWAY}" "listen      8080 default_server;"
  assert_contains "${GATEWAY}" "return      444;"
  assert_contains "${GATEWAY}" "server_name api.example.com;"
}

test_gateway_points_at_the_live_colour() {
  _render
  assert_contains "${NGINX}" "server app-blue:3000 "
  echo green >"${HOME}/.heisenberg/demo/state/active-color"
  run "${HB}" render
  assert_contains "$(cat "${HOME}/.heisenberg/demo/config/nginx/nginx.conf")" "server app-green:3000 "
}

test_render_color_flag() {
  _render
  run "${HB}" render --color green
  assert_contains "$(cat "${HOME}/.heisenberg/demo/config/nginx/nginx.conf")" "server app-green:3000 "
}

test_method_allow_list() {
  _render "HB_ALLOWED_METHODS='GET POST'"
  local map; map="$(sed -n '/map \$request_method/,/}/p' <<<"${NGINX}")"
  assert_match "${map}" 'GET +0;'
  assert_match "${map}" 'POST +0;'
  assert_not_contains "${map}" "DELETE"
  assert_contains "${GATEWAY}" "return 405;"
}

test_readiness_is_never_public() {
  _render "HB_READY_PATH=/healthz/ready"
  local public admin
  public="$(sed -n '/server_name api.example.com/,/^}/p' <<<"${GATEWAY}")"
  admin="$(sed -n '/listen      8081/,/^}/p' <<<"${GATEWAY}")"
  assert_contains "$(sed -n '/location = \/healthz\/ready/,/}/p' <<<"${public}")" "return 404"
  assert_contains "$(sed -n '/location = \/healthz\/ready/,/}/p' <<<"${admin}")" "proxy_pass http://hb_app;"
}

test_metrics_public_404_admin_proxied() {
  _render "HB_APP_METRICS_PATH=/metrics"
  local public; public="$(sed -n '/server_name api.example.com/,/^}/p' <<<"${GATEWAY}")"
  assert_contains "$(sed -n '/location = \/metrics/,/}/p' <<<"${public}")" "return 404"
}

test_admin_port_is_restricted() {
  _render
  local admin; admin="$(sed -n '/listen      8081/,/^}/p' <<<"${GATEWAY}")"
  assert_contains "${admin}" "deny        all;"
  assert_contains "${admin}" "stub_status;"
}

test_webhooks_get_their_own_rate() {
  _render 'HB_HOOK_PATHS="/hooks/a /hooks/b"' "HB_HOOK_RATE=5r/s" "HB_HOOK_BURST=7"
  assert_contains "${GATEWAY}" "location = /hooks/a {"
  assert_contains "${GATEWAY}" "location = /hooks/b {"
  assert_contains "${GATEWAY}" "limit_req zone=hb_hook burst=7 nodelay;"
  assert_contains "${NGINX}" "zone=hb_hook:1m  rate=5r/s;"
}

test_blocked_prefix_matches_itself_not_longer_words() {
  _render 'HB_BLOCKED_PREFIXES="/admin/ /v1.internal"'
  assert_contains "${GATEWAY}" 'location ~* ^/admin(?:/|$) {'
  assert_contains "${GATEWAY}" 'location ~* ^/v1\.internal(?:/|$) {'
}

test_hsts_toggle() {
  _render
  assert_contains "${GATEWAY}" "Strict-Transport-Security"
  _render "HB_HSTS=off"
  assert_not_contains "${GATEWAY}" "Strict-Transport-Security"
}

test_security_txt_only_with_a_contact() {
  _render
  assert_not_contains "${GATEWAY}" "security.txt"
  _render "HB_SECURITY_CONTACT=sec@example.com"
  assert_contains "${GATEWAY}" "Contact: mailto:sec@example.com"
}

test_scanner_paths_and_dotfiles_are_dropped() {
  _render
  assert_contains "${GATEWAY}" 'location ~ /\. {'
  assert_contains "${GATEWAY}" "wp-|xmlrpc|phpmyadmin"
}

test_forwarded_for_is_reset_not_appended() {
  _render
  local proxy; proxy="$(cat "${HOME}/.heisenberg/demo/config/nginx/proxy.conf")"
  assert_contains "${proxy}" 'proxy_set_header X-Forwarded-For   $remote_addr;'
  assert_not_contains "${proxy}" "proxy_add_x_forwarded_for"
}

test_rate_and_body_limits() {
  _render "HB_RATE=10r/s" "HB_BURST=20" "HB_MAX_BODY=1m" "HB_CONN_LIMIT=9"
  assert_contains "${NGINX}" "zone=hb_app:10m  rate=10r/s;"
  assert_contains "${NGINX}" "client_max_body_size        1m;"
  assert_contains "${GATEWAY}" "limit_req zone=hb_app burst=20 nodelay;"
  assert_contains "${GATEWAY}" "limit_conn  hb_conn 9;"
}

test_gateway_mounts_the_config_directory_not_the_file() {
  _render
  local nginx; nginx="$(awk '/^  nginx:/{f=1} /^  [a-z-]+:$/ && !/nginx/{f=0} f' <<<"${COMPOSE}")"
  assert_not_contains "${nginx}" "nginx.conf:/etc/nginx/nginx.conf"
  assert_contains "${nginx}" '"-c", "/etc/nginx/heisenberg/nginx.conf"'
}
