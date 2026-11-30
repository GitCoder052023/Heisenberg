# hb-command: firewall
# hb-summary: Latch the published ports shut to the network with pf (optional)
# hb-config:  required
# hb-usage:   hb firewall status | sudo hb firewall apply | sudo hb firewall revert
# hb-help:    Every port Heisenberg publishes is already bound to 127.0.0.1, so
# hb-help:    today nothing is reachable from the network. This adds a pf anchor
# hb-help:    that drops inbound traffic to those ports on every interface but
# hb-help:    loopback, so a future edit that lost a 127.0.0.1: prefix cannot
# hb-help:    expose them either. Docker publishes from inside its VM, past the
# hb-help:    macOS application firewall; pf filters by port, so it still holds.
# hb-help:
# hb-help:    apply and revert need root and leave a backup of /etc/pf.conf.

hb_use host

cmd_firewall() {
  local name anchor_file daemon
  name="$(hb_pf_anchor_name)"
  anchor_file="${HB_PF_ANCHORS}/${name}"
  daemon="${HB_LAUNCH_DAEMONS}/${name}.pf.plist"
  case "${1:-status}" in
    status)
      hb_info "anchor   $([[ -f "${anchor_file}" ]] && echo "installed (${anchor_file})" || echo 'not installed')"
      hb_info "pf.conf  $(grep -q "anchor \"${name}\"" "${HB_PF_CONF}" 2>/dev/null && echo declared || echo 'not declared')"
      hb_info "at boot  $([[ -f "${daemon}" ]] && echo "loaded by ${daemon}" || echo 'no loader')"
      hb_info "ports    $(hb_pf_ports)"
      ;;
    apply)
      _fw_root apply
      hb_step "Installing the pf anchor ${name}"
      mkdir -p "${HB_PF_ANCHORS}"
      hb_render_template "${HB_HOME}/host/pf/anchor.template" "${anchor_file}" \
        __APP_NAME__ "${HB_APP_NAME}" __PORTS__ "$(hb_pf_ports)"
      chmod 644 "${anchor_file}"
      if ! grep -q "anchor \"${name}\"" "${HB_PF_CONF}"; then
        cp "${HB_PF_CONF}" "${HB_PF_CONF}.pre-heisenberg-${name}"
        printf 'anchor "%s"\nload anchor "%s" from "%s"\n' "${name}" "${name}" "${anchor_file}" >>"${HB_PF_CONF}"
        hb_info "declared in ${HB_PF_CONF} (backup: ${HB_PF_CONF}.pre-heisenberg-${name})"
      fi
      "${HB_PFCTL_BIN}" -n -f "${HB_PF_CONF}" 2>&1 | hb_indent
      "${HB_PFCTL_BIN}" -E -f "${HB_PF_CONF}" 2>&1 | hb_indent || true
      _fw_loader "${daemon}" "${name}"
      hb_info "applied: ports $(hb_pf_ports) are closed to every interface but loopback"
      ;;
    revert)
      _fw_root revert
      hb_step "Removing the pf anchor ${name}"
      "${HB_LAUNCHCTL_BIN}" bootout "system/${name}.pf" >/dev/null 2>&1 || true
      rm -f "${daemon}"
      if grep -q "anchor \"${name}\"" "${HB_PF_CONF}" 2>/dev/null; then
        cp "${HB_PF_CONF}" "${HB_PF_CONF}.heisenberg-revert-backup"
        grep -vF "\"${name}\"" "${HB_PF_CONF}" >"${HB_PF_CONF}.tmp" && mv "${HB_PF_CONF}.tmp" "${HB_PF_CONF}"
      fi
      rm -f "${anchor_file}"
      "${HB_PFCTL_BIN}" -f "${HB_PF_CONF}" 2>&1 | hb_indent || true
      hb_info "reverted"
      ;;
    *) hb_fail "usage: hb firewall status | apply | revert" ;;
  esac
}

_fw_root() {
  [[ "${HB_FIREWALL_TEST:-}" == "1" || "${EUID}" -eq 0 ]] && return 0
  hb_fail "this changes the system firewall and needs root:
    sudo ${HB_HOME}/bin/hb --config ${HB_CONFIG_FILE} firewall $1"
}

# pf forgets its rules at boot; a one-shot system daemon loads them again.
_fw_loader() {
  local plist="$1" name="$2"
  cat >"${plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${name}.pf</string>
    <key>ProgramArguments</key>
    <array><string>/sbin/pfctl</string><string>-E</string><string>-f</string><string>/etc/pf.conf</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><false/>
</dict>
</plist>
PLIST
  chmod 644 "${plist}"
  [[ "${HB_FIREWALL_TEST:-}" == "1" ]] || chown root:wheel "${plist}"
  "${HB_LAUNCHCTL_BIN}" bootout "system/${name}.pf" >/dev/null 2>&1 || true
  "${HB_LAUNCHCTL_BIN}" bootstrap system "${plist}" 2>/dev/null || true
  hb_info "boot-time loader ${plist}"
}
