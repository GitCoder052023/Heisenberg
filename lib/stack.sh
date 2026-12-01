# Rendering the runtime stack: compose file, Redis, guard.
# shellcheck shell=bash
#
# Everything is rendered into $HB_RENDERED (mode 700) from the templates under
# stack/ and the settings. Docker mounts the rendered files read-only. Nothing
# here starts or stops anything.

hb_use state gateway

# A YAML double-quoted scalar. '$' is doubled because compose interpolates
# ${...} everywhere in the file, and a literal value must stay literal.
_hb_yq() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  v="${v//\$/\$\$}"
  printf '"%s"' "${v}"
}

hb_render_redis() {
  local password
  password="$(hb_env_get "${HB_ENV_FILE}" REDIS_PASSWORD || true)"
  [[ "${password}" =~ ^[A-Fa-f0-9]{32,}$ ]] || \
    hb_fail "HB_REDIS=on needs REDIS_PASSWORD (32+ hex characters) in ${HB_ENV_FILE}. Generate one: openssl rand -hex 32"
  # Readable by the container's redis user (uid 999): on Linux a bind-mounted
  # file keeps its host owner and mode, and the container drops every
  # capability, so a 600 file of ours is unreadable to it. No secret in it.
  hb_render_template "${HB_HOME}/stack/redis/redis.conf.template" "${HB_RENDERED}/redis.conf" \
    __MAX_MEMORY__ "${HB_REDIS_MAX_MEMORY}" __EVICTION__ "${HB_REDIS_EVICTION}"
  chmod 644 "${HB_RENDERED}/redis.conf"
  # The password: read by compose on the host (env_file), never mounted.
  ( umask 077; printf 'REDIS_PASSWORD=%s\n' "${password}" >"${HB_RENDERED}/redis.env" )
  chmod 600 "${HB_RENDERED}/redis.env"
}

# The in-container half of the env policy. Installed only when HB_APP_COMMAND
# is set, because overriding the entrypoint discards the image's own CMD.
hb_render_guard() {
  mkdir -p "${HB_RENDERED}/guard"
  install -m 644 "${HB_HOME}/stack/guard/hb-guard.sh" "${HB_RENDERED}/guard/hb-guard.sh"
  # The same rule lines the host checks; empty when there is no envPolicy.
  ( umask 022; printf '%s\n' "${HB_POLICY_RULES}" >"${HB_RENDERED}/guard/policy.env" )
}

hb_render_compose() {
  local f="${HB_RENDERED}/compose.yml" redis=0 guard=0 host_ip
  host_ip="$(hb_container_host_ip)"
  hb_is_on "${HB_REDIS}" && redis=1
  [[ -n "${HB_APP_COMMAND}" ]] && guard=1

  {
    cat <<EOF
# Rendered by hb from heisenberg.json. Do not edit: rewritten on every deploy.
# The image tag each colour runs comes from the environment at run time
# (HB_TAG_BLUE / HB_TAG_GREEN), read from state by lib/compose.sh.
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
    # routable address. On Docker Engine the admin port is also bound to the
    # bridge address containers reach the host at (hb_container_host_ip), for
    # the monitoring stack and the CI runners' guard.
    ports:
      - "127.0.0.1:${HB_GATEWAY_PORT}:8080"
      - "127.0.0.1:${HB_ADMIN_PORT}:8081"$( [[ -n "${host_ip}" ]] && printf '\n      - "%s:%s:8081"' "${host_ip}" "${HB_ADMIN_PORT}")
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
    # The full config, password included, goes to the container's own tmpfs
    # (mode 600, its redis user), and redis runs on that: the password is
    # never on a command line, which every local user could read with ps.
    env_file:
      - $(_hb_yq "${HB_RENDERED}/redis.env")
    command:
      - sh
      - -c
      - 'umask 077 && { cat /usr/local/etc/redis/redis.conf; printf "requirepass %s\\n" "\$\$REDIS_PASSWORD"; } >/tmp/redis.conf && unset REDIS_PASSWORD && exec redis-server /tmp/redis.conf'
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
      test: ["CMD-SHELL", "REDISCLI_AUTH=\"\$\$(sed -n 's/^requirepass //p' /tmp/redis.conf)\" redis-cli ping | grep -q PONG"]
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
