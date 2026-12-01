# hb-command: obs
# hb-summary: Metrics, logs, dashboards and Telegram alerts (optional)
# hb-config:  required
# hb-usage:   hb obs init | render [--check] | up | down | status | test-alert | logs <service>
# hb-help:    Prometheus, Alertmanager (to Telegram), Loki, Grafana Alloy, Grafana and
# hb-help:    exporters, as a compose project of their own (observability.project). They watch
# hb-help:    the app stack, the gateway, the tunnel, the public and admin endpoints,
# hb-help:    both disks and the deploy state, and never start, stop or reconfigure
# hb-help:    the app stack: stop them all and the backend serves exactly as before.
# hb-help:
# hb-help:    init        create observability.envFile (mode 600) with a generated Grafana
# hb-help:                password; put your Telegram bot token and chat id in it
# hb-help:    render      write the configs into HB_RENDERED/observability; with
# hb-help:                --check, also validate every one with the pinned binaries
# hb-help:                (promtool, amtool, loki, alloy, blackbox, compose) in
# hb-help:                throwaway containers with no network
# hb-help:    up          render, check, start or update the stack, and apply the new
# hb-help:                configs to the running services
# hb-help:    down        stop and remove the containers. The metrics and logs live in
# hb-help:                volumes, which are kept
# hb-help:    status      containers, scrape targets, probes and firing alerts
# hb-help:    test-alert  send one alert through Alertmanager to Telegram; it resolves
# hb-help:                itself after five minutes
# hb-help:    logs        follow one service's logs (prometheus, loki, alloy, ...)
# hb-help:
# hb-help:    Grafana, Prometheus and Alertmanager listen on 127.0.0.1 only
# hb-help:    (ports.grafana, ports.prometheus, ports.alertmanager). From another
# hb-help:    device, use an SSH tunnel: ssh -N -L 3000:127.0.0.1:3000 you@this-mac.local
# hb-help:
# hb-help:    Never `docker compose down -v` this project: -v deletes the metrics and
# hb-help:    logs. It runs on the Mac it watches, so it goes silent when the Mac does;
# hb-help:    the edge worker's uptime check (hb edge) covers that.

hb_use obs

cmd_obs() {
  local action="${1:-}"
  (($#)) && shift
  case "${action}" in
    init)
      [[ $# -eq 0 ]] || hb_fail "hb obs init takes no options"
      hb_step "Observability secrets"
      hb_obs_init_env
      hb_hint "Add TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID to ${HB_OBS_ENV_FILE}, then: hb obs up"
      ;;
    render)
      local check=0
      case "${1:-}" in --check) check=1 ;; "") ;; *) hb_fail "unknown option: $1 (see: hb help obs)" ;; esac
      hb_step "Rendering the observability stack"
      hb_obs_render
      hb_info "${HB_OBS_DIR}/compose.yml"
      hb_info "${HB_OBS_DIR}/config/"
      hb_obs_telegram_on || hb_warn "Telegram is not set up: alerts fire, but go nowhere"
      if ((check)); then
        hb_require_docker
        hb_step "Checking it with the pinned binaries"
        hb_obs_check
      fi
      ;;
    up)
      [[ $# -eq 0 ]] || hb_fail "hb obs up takes no options"
      hb_obs_up
      hb_obs_status
      ;;
    down)
      [[ $# -eq 0 ]] || hb_fail "hb obs down takes no options"
      hb_step "Stopping ${HB_OBS_PROJECT} (metrics and logs are kept)"
      hb_obs_down
      ;;
    status)
      [[ $# -eq 0 ]] || hb_fail "hb obs status takes no options"
      hb_require_docker
      hb_obs_status
      ;;
    test-alert)
      [[ $# -eq 0 ]] || hb_fail "hb obs test-alert takes no options"
      hb_obs_load_env
      hb_step "Sending a test alert through Alertmanager"
      hb_obs_test_alert
      if hb_obs_telegram_on; then
        hb_info "sent; it reaches Telegram after group_wait (30s)"
      else
        hb_warn "sent, but Telegram is not set up: it shows only in Alertmanager and Grafana"
      fi
      ;;
    logs)
      [[ $# -eq 1 && "$1" =~ ^[a-z][a-z0-9-]*$ ]] || hb_fail "usage: hb obs logs <service>"
      hb_require_docker
      hb_obs_compose logs --tail 100 -f "$1"
      ;;
    "") hb_command_help obs; return 2 ;;
    *) hb_fail "unknown action: ${action} (see: hb help obs)" ;;
  esac
}
