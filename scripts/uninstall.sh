#!/bin/bash
# Removes the helper (asks for your password if it is installed) and the app.
set -euo pipefail
cd "$(dirname "$0")"
source ./installed-app.sh
check_app
LABEL=com.pislop.crowsnest.helper
if [[ -e /Library/PrivilegedHelperTools/$LABEL || -e /Library/LaunchDaemons/$LABEL.plist ||
      -e "/Library/Application Support/Crowsnest/awake" || -e /var/run/$LABEL.sock ]] ||
   /bin/launchctl print "system/$LABEL" >/dev/null 2>&1; then
  sudo /bin/bash ./uninstall-helper.sh
fi
stop_app
rm -rf "$DEST"
echo "Removed. If you turned on Open at login, also check System Settings > General > Login Items."
