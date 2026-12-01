# hb-command: harden
# hb-summary: Show, and with --apply set, the system settings a server wants (macOS or Linux)
# hb-config:  none
# hb-usage:   hb harden [--apply] [--no-sleep]
# hb-help:    Without --apply: prints each setting, its current value and the
# hb-help:    command that would change it. Nothing changes.
# hb-help:
# hb-help:    macOS:
# hb-help:      autorestart   start again by itself after a power cut
# hb-help:      womp          wake for network access
# hb-help:      firewall      macOS application firewall on, stealth mode
# hb-help:      updates       automatic security updates
# hb-help:      --no-sleep    also never sleep (only if this Mac should always be
# hb-help:                    on; Heisenberg does not assume that)
# hb-help:
# hb-help:    Linux (systemd):
# hb-help:      time sync     NTP on (timedatectl), so certificates and logs agree
# hb-help:      docker        Docker Engine starts at boot (when docker.service exists)
# hb-help:      linger        your user units (hb agents) start at boot, without a login
# hb-help:      --no-sleep    also mask the sleep, suspend and hibernate targets
# hb-help:
# hb-help:    --apply needs root: sudo hb harden --apply

hb_use host

cmd_harden() {
  local apply=0 nosleep=0
  while (($#)); do
    case "$1" in --apply) apply=1 ;; --no-sleep) nosleep=1 ;; *) hb_fail "unknown option: $1" ;; esac
    shift
  done
  if ((apply)) && [[ "${EUID}" -ne 0 && "${HB_HARDEN_TEST:-}" != "1" ]]; then
    hb_fail "--apply changes system settings and needs root: sudo ${HB_HOME}/bin/hb harden --apply"
  fi
  if hb_is_linux; then _harden_linux; else _harden_macos; fi
  ((apply)) || hb_hint "nothing changed; apply with: sudo ${HB_HOME}/bin/hb harden --apply$( ((nosleep)) && echo ' --no-sleep')"
}

_harden_macos() {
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
}

# Only what is listed here is ever changed, and only through systemd's own tools.
_harden_linux() {
  local sc="${HB_SYSTEMCTL_BIN}" lc="${HB_LOGINCTL_BIN}" td="${HB_TIMEDATECTL_BIN}"
  _h "time sync (NTP)" "$("${td}" show -p NTP --value 2>/dev/null || true)" "${td} set-ntp true"
  if "${sc}" list-unit-files docker.service 2>/dev/null | grep -q '^docker\.service'; then
    _h "Docker starts at boot" "$("${sc}" is-enabled docker.service 2>/dev/null || true)" "${sc} enable docker.service"
  else
    printf '  %-28s %-10s %s\n' "Docker starts at boot" "n/a" "(no docker.service; Docker Desktop starts with your session)"
  fi
  # The account that runs hb: the one that called sudo, not root.
  local user="${SUDO_USER:-${USER:-$(id -un)}}"
  if [[ "${user}" == "root" ]]; then
    printf '  %-28s %-10s %s\n' "lingering" "n/a" "(run with sudo from the account that runs hb)"
  else
    local linger; linger="$("${lc}" show-user "${user}" -p Linger --value 2>/dev/null || true)"
    _h "lingering for ${user}" "${linger:-no}" "${lc} enable-linger ${user}"
  fi
  if ((nosleep)); then
    local t masked=yes
    for t in sleep suspend hibernate hybrid-sleep; do
      [[ "$("${sc}" is-enabled "${t}.target" 2>/dev/null || true)" == "masked" ]] || masked=no
    done
    _h "sleep targets masked" "${masked}" "${sc} mask sleep.target suspend.target hibernate.target hybrid-sleep.target"
  fi
  hb_hint "restart after a power cut is a firmware (BIOS/UEFI) setting on most machines; set it there"
}

_h() {   # label current command
  printf '  %-28s %-10s %s\n' "$1" "${2:-?}" "$( ((apply)) && echo "-> $3" || echo "(would run: $3)")"
  if ((apply)); then
    # shellcheck disable=SC2086
    eval "$3" >/dev/null 2>&1 || hb_warn "failed: $3"
  fi
}
