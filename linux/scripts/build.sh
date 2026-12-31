#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -c 'import gi; gi.require_version("Gtk", "4.0"); gi.require_version("Adw", "1"); from gi.repository import Adw, Gtk'
python3 scripts/check-usage.py
cargo test --release --locked --quiet
cargo build --release --locked
runtime=$(mktemp -d)
config="$runtime/config"
trap 'rm -f "$config" "$runtime"/wayland-*; rmdir "$runtime"' EXIT
{ echo 'set $mod Mod4'; cat sway.conf; } > "$config"
XDG_RUNTIME_DIR="$runtime" WLR_BACKENDS=headless WLR_RENDERER=pixman sway --validate -c "$config"
[[ "${1:-}" == --no-install ]] && exit 0
install -Dm755 "${CARGO_TARGET_DIR:-target}/release/pislop-crowsnest" "$HOME/.local/bin/pislop-crowsnest"
install -Dm644 -t "${XDG_DATA_HOME:-$HOME/.local/share}/pislop-crowsnest" sway.conf waybar.css
data="${XDG_DATA_HOME:-$HOME/.local/share}"
install -Dm644 ../docs/icon.png "$data/icons/hicolor/256x256/apps/com.pislop.crowsnest.png"
install -Dm644 com.pislop.crowsnest.desktop "$data/applications/com.pislop.crowsnest.desktop"
