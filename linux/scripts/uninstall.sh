#!/bin/bash
# Keep traffic history. Remove the include from Sway before uninstalling. Waybar starts without its file, but hides the module.
set -euo pipefail
share="${XDG_DATA_HOME:-$HOME/.local/share}/pislop-crowsnest"
rm -f "$HOME/.local/bin/pislop-crowsnest" "$share/sway.conf" "$share/waybar.css" "$share/waybar.jsonc"
rmdir "$share" 2>/dev/null || true
data="${XDG_DATA_HOME:-$HOME/.local/share}"
rm -f "$data/icons/hicolor/256x256/apps/com.pislop.crowsnest.png" "$data/applications/com.pislop.crowsnest.desktop"
