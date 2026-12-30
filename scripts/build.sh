#!/bin/bash
# Builds the app, moves it to ~/Applications, and starts it on first install or if it was running.
# Needs only the Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/installed-app.sh
if [[ "${1:-}" != --no-install ]]; then check_app; fi
TARGET="$(uname -m)-apple-macos14.0"
APP=build/Crowsnest.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
clang -O3 -Wall -Wextra -target "$TARGET" -c Sources/scanner.c -o build/scanner.o
swiftc -O -swift-version 5 -target "$TARGET" Shared/*.swift Helper/main.swift -o "$APP/Contents/MacOS/crowsnest-helper"
swiftc -O -swift-version 5 -target "$TARGET" -import-objc-header Sources/scanner.h \
  Shared/*.swift Sources/*.swift build/scanner.o -o "$APP/Contents/MacOS/Crowsnest"
rm -rf build/AppIcon.iconset
"$APP/Contents/MacOS/Crowsnest" --render-app-icon build/AppIcon.iconset
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" build/AppIcon.iconset
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.pislop.crowsnest</string>
<key>CFBundleName</key><string>Crowsnest</string>
<key>CFBundleExecutable</key><string>Crowsnest</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
P
cp scripts/install-helper.sh scripts/uninstall-helper.sh "$APP/Contents/Resources/"
codesign --force --sign - "$APP/Contents/MacOS/crowsnest-helper"
codesign --force --sign - "$APP"

if [[ "${1:-}" == --no-install ]]; then echo "Built $PWD/$APP"; exit 0; fi
stop_app
mkdir -p "$HOME/Applications"
# Moved, not copied: with a second copy in build/, macOS can open that one at login, next to the installed one.
rm -rf "$DEST"; mv "$APP" "$DEST"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/$APP" >/dev/null 2>&1 || true
"$LSREGISTER" -f "$DEST"
if [[ $START != no ]]; then open "$DEST"; fi
echo "Installed $DEST"
