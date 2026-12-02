#!/bin/bash
# Builds Tweak.app: the Swift menu bar app with the Node bridge inside it.
#   ./build.sh            build to mac/build/Tweak.app
#   ./build.sh --install  also copy it to ~/Applications and (re)start it
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
APP="build/Tweak.app"
VERSION="$(node -p "require('$ROOT/package.json').version")"

swift build -c release --arch arm64 --arch x86_64 2>&1 | grep -vE "^\[" || true
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/Tweak"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tweak"
cp Resources/AppIcon.icns "$APP/Contents/Resources/" 2>/dev/null || true

# The bridge and its one dependency. Tests and the fake CLI stay behind.
rsync -a --exclude '*.test.js' --exclude 'fake-claude.js' "$ROOT/bridge/" "$APP/Contents/Resources/bridge/"
mkdir -p "$APP/Contents/Resources/node_modules"
rsync -a "$ROOT/node_modules/ws" "$APP/Contents/Resources/node_modules/"
cp "$ROOT/package.json" "$APP/Contents/Resources/package.json"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Tweak</string>
  <key>CFBundleDisplayName</key><string>Tweak</string>
  <key>CFBundleIdentifier</key><string>com.dobrinov.tweak</string>
  <key>CFBundleExecutable</key><string>Tweak</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>Tweak</string>
    <key>CFBundleURLSchemes</key><array><string>tweak</string></array>
  </dict></array>
  <key>NSAppleEventsUsageDescription</key><string>Tweak asks your browser for the page's address when you point at it.</string>
</dict>
</plist>
PLIST

# Sign with a stable identity when there is one: macOS ties the Accessibility and
# Screen Recording permissions to it, so they survive rebuilds. TWEAK_SIGN overrides.
IDENTITY="${TWEAK_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $2; exit}')}"
# The first time, macOS asks to let codesign use the key: click Always Allow. If nobody
# answers within a minute, sign ad hoc (works, but the permissions must be granted again).
sign() { perl -e 'alarm shift; exec @ARGV' "$1" codesign --force --deep --sign "$2" "$APP" >/dev/null 2>&1; }
if [[ -n "$IDENTITY" ]] && sign 60 "$IDENTITY"; then
  echo "Built $APP (signed: $IDENTITY)"
else
  sign 30 - && echo "Built $APP (signed ad hoc: grant Accessibility and Screen Recording again after each build)"
fi

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Tweak 2>/dev/null && sleep 0.5 || true
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Tweak.app"
  cp -R "$APP" "$HOME/Applications/Tweak.app"
  open "$HOME/Applications/Tweak.app"
  echo "Installed to ~/Applications/Tweak.app and started it"
fi
