#!/bin/bash
# Keep traffic history. Remove the includes from Sway and Waybar before uninstalling.
set -euo pipefail
share="${XDG_DATA_HOME:-$HOME/.local/share}/pislop-crowsnest"
rm -f "$HOME/.local/bin/pislop-crowsnest" "$share/sway.conf" "$share/waybar.css"
rmdir "$share" 2>/dev/null || true
data="${XDG_DATA_HOME:-$HOME/.local/share}"
rm -f "$data/icons/hicolor/256x256/apps/com.pislop.crowsnest.png" "$data/applications/com.pislop.crowsnest.desktop"
