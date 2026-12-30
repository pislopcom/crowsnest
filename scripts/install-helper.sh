#!/bin/bash
# Run as root by the app: installs the keep-awake helper. Usage: install-helper.sh <helper binary> <uid>
set -euo pipefail
LABEL=com.pislop.crowsnest.helper
BIN="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
[[ $# -eq 2 && -f "$1" && "$2" =~ ^[1-9][0-9]*$ ]] || { echo "bad arguments" >&2; exit 1; }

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

/bin/mkdir -p /Library/PrivilegedHelperTools
stage=$(/usr/bin/mktemp -d "$BIN.XXXXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
/usr/bin/install -o root -g wheel -m 755 "$1" "$stage/new"
/bin/cat > "$stage/new.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$BIN</string><string>--uid</string><string>$2</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
</dict></plist>
P
/usr/sbin/chown root:wheel "$stage/new.plist"
/bin/chmod 644 "$stage/new.plist"
if [[ -e "$BIN" ]]; then /bin/cp -p "$BIN" "$stage/old"; fi
if [[ -e "$PLIST" ]]; then /bin/cp -p "$PLIST" "$stage/old.plist"; fi

start_helper() {
  local loaded=
  # launchd can refuse for a moment after the old job is gone.
  for _ in {1..10}; do
    if /bin/launchctl bootstrap system "$PLIST" 2>/dev/null; then loaded=1; break; fi
    /bin/sleep 0.5
  done
  if [[ -z "$loaded" ]]; then echo "launchd refused to start the helper" >&2; return 1; fi
  for _ in {1..20}; do
    if [[ -S "/var/run/$LABEL.sock" ]] &&
       /bin/launchctl print "system/$LABEL" 2>/dev/null | /usr/bin/grep 'state = running' >/dev/null; then return 0; fi
    /bin/sleep 0.5
  done
  return 1
}

stop_helper
if /bin/rm -f "/var/run/$LABEL.sock" &&
   /bin/mv -f "$stage/new" "$BIN" && /bin/mv -f "$stage/new.plist" "$PLIST" && start_helper; then
  exit 0
fi
echo "Could not start the new Crowsnest helper. Restoring the previous installation." >&2
trap 'echo "Recovery failed. Backups are in $stage." >&2' EXIT
stop_helper
if [[ -e "$stage/old" ]]; then /bin/mv -f "$stage/old" "$BIN"; else /bin/rm -f "$BIN"; fi
if [[ -e "$stage/old.plist" ]]; then
  /bin/mv -f "$stage/old.plist" "$PLIST"
  /bin/rm -f "/var/run/$LABEL.sock"
  if [[ -e "$BIN" ]]; then start_helper || echo "The previous helper couldn't be restarted." >&2; fi
else
  /bin/rm -f "$PLIST"
fi
trap '/bin/rm -rf "$stage"' EXIT
exit 1
