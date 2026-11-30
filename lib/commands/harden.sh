# hb-command: harden
# hb-summary: Show, and with --apply set, the macOS settings a server Mac wants
# hb-config:  none
# hb-usage:   hb harden [--apply] [--no-sleep]
# hb-help:    Without --apply: prints each setting, its current value and the
# hb-help:    command that would change it. Nothing changes.
# hb-help:
# hb-help:      autorestart   start again by itself after a power cut
# hb-help:      womp          wake for network access
# hb-help:      firewall      macOS application firewall on, stealth mode
# hb-help:      updates       automatic security updates
# hb-help:      --no-sleep    also never sleep (only if this Mac should always be
# hb-help:                    on; Heisenberg does not assume that)
# hb-help:
# hb-help:    --apply needs root: sudo hb harden --apply

cmd_harden() {
  local apply=0 nosleep=0
  while (($#)); do
    case "$1" in --apply) apply=1 ;; --no-sleep) nosleep=1 ;; *) hb_fail "unknown option: $1" ;; esac
    shift
  done
  if ((apply)) && [[ "${EUID}" -ne 0 ]]; then
    hb_fail "--apply changes system settings and needs root: sudo ${HB_HOME}/bin/hb harden --apply"
  fi
  local fw=/usr/libexec/ApplicationFirewall/socketfilterfw
  _h "autorestart after power loss" "$(pmset -g 2>/dev/null | awk '/autorestart/ {print $2}')" "pmset -a autorestart 1"
  _h "wake for network access"      "$(pmset -g 2>/dev/null | awk '/womp/ {print $2}')"        "pmset -a womp 1"
  _h "application firewall"         "$("${fw}" --getglobalstate 2>/dev/null | sed 's/.*is //' || echo '?')" "${fw} --setglobalstate on"
  _h "firewall stealth mode"        "$("${fw}" --getstealthmode 2>/dev/null | sed 's/.*is //' || echo '?')" "${fw} --setstealthmode on"
  _h "automatic security updates"   "$(defaults read /Library/Preferences/com.apple.SoftwareUpdate CriticalUpdateInstall 2>/dev/null || echo unset)" \
    "defaults write /Library/Preferences/com.apple.SoftwareUpdate CriticalUpdateInstall -bool true"
  if ((nosleep)); then
    _h "never sleep"      "$(pmset -g 2>/dev/null | awk '$1 == "sleep" {print $2}')"     "pmset -a sleep 0"
    _h "never disk sleep" "$(pmset -g 2>/dev/null | awk '$1 == "disksleep" {print $2}')" "pmset -a disksleep 0"
  fi
  ((apply)) || hb_hint "nothing changed; apply with: sudo ${HB_HOME}/bin/hb harden --apply$( ((nosleep)) && echo ' --no-sleep')"
}

_h() {   # label current command
  printf '  %-28s %-10s %s\n' "$1" "${2:-?}" "$( ((apply)) && echo "-> $3" || echo "(would run: $3)")"
  if ((apply)); then
    # shellcheck disable=SC2086
    eval "$3" >/dev/null 2>&1 || hb_warn "failed: $3"
  fi
}
