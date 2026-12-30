#!/bin/bash
# Run as root: removes the helper and restores normal sleep if the helper had changed it.
set -euo pipefail
LABEL=com.pislop.crowsnest.helper
STATE="/Library/Application Support/Crowsnest"
BIN="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"

stop_helper() {
  /bin/launchctl bootout "system/$LABEL" 2>/dev/null || true
  for _ in {1..20}; do
    /bin/launchctl print "system/$LABEL" >/dev/null 2>&1 || return 0
    /bin/sleep 0.5
  done
  if /bin/launchctl print "system/$LABEL" >/dev/null 2>&1; then
    echo "The Crowsnest helper is still loaded. Try again later." >&2
    return 1
  fi
}

sleep_restored() {
  /usr/bin/pmset -a disablesleep 0 || return 1
  # The setting can arrive a moment after pmset is done. No line means it was never set.
  for _ in {1..5}; do
    /usr/bin/pmset -g | /usr/bin/awk '$1 == "SleepDisabled" && $2 != "0" { on = 1 } END { exit on }' && return 0
    /bin/sleep 0.5
  done
  return 1
}

stop_helper
if [[ -e "$STATE/awake" ]]; then
  if ! sleep_restored; then
    echo "Could not restore normal sleep. The helper files were kept. Try again." >&2
    exit 1
  fi
  /bin/rm -f "$STATE/awake"
fi
/bin/rm -f "$PLIST" "$BIN" "/var/run/$LABEL.sock"
/bin/rmdir "$STATE" 2>/dev/null || true
