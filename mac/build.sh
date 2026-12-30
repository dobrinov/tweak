#!/bin/bash
# Builds Tweak.app: the Swift menu bar app with the Node bridge inside it.
#   ./build.sh            build to mac/build/Tweak.app
#   ./build.sh --install  also copy it to ~/Applications and (re)start it
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
APP="build/Tweak.app"
VERSION="$(node -p "require('$ROOT/package.json').version")"

# Stop here if it doesn't compile, rather than packaging the previous binary.
if ! swift build -c release --arch arm64 --arch x86_64 > .build/last.log 2>&1; then
  grep -E "error:" .build/last.log | grep -v "Command line" | head -20 >&2
  echo "Build failed (full log: mac/.build/last.log)" >&2
  exit 1
fi
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/Tweak"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tweak"
cp Resources/AppIcon.icns "$APP/Contents/Resources/" 2>/dev/null || true

# The bridge and its one dependency. Tests and the fake CLI stay behind.
rsync -a --exclude '*.test.js' --exclude 'fake-claude.js' "$ROOT/bridge/" "$APP/Contents/Resources/bridge/"
# What the dev helper shares with the browser extension.
mkdir -p "$APP/Contents/Resources/extension"
cp "$ROOT/extension/inspect.js" "$APP/Contents/Resources/extension/"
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
# Always the same key, so macOS keeps Tweak's permissions: Apple Development first.
ids="$(security find-identity -v -p codesigning 2>/dev/null)"
IDENTITY="${TWEAK_SIGN:-$(awk -F'"' '/Apple Development/ {print $2; exit}' <<<"$ids")}"
IDENTITY="${IDENTITY:-$(awk -F'"' '/Developer ID Application/ {print $2; exit}' <<<"$ids")}"
# macOS asks to let codesign use the key: click Allow (or Always Allow to stop the
# prompts). If nobody answers within two minutes, sign ad hoc (works, but the
# permissions must be granted again).
sign() { perl -e 'alarm shift; exec @ARGV' "$1" codesign --force --deep --sign "$2" "$APP" >/dev/null 2>&1; }
if [[ -n "$IDENTITY" ]] && { echo "Signing with $IDENTITY: answer the keychain prompt (Allow)…"; sign 120 "$IDENTITY"; }; then
  echo "Built $APP (signed: $IDENTITY)"
else
  sign 30 - && echo "Built $APP (signed ad hoc: grant Accessibility and Screen Recording again after each build)"
fi

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Tweak 2>/dev/null && sleep 0.5 || true
  pkill -f "Tweak.app/Contents/Resources/bridge/cli.js" 2>/dev/null || true
  # /Applications if we can write there, else ~/Applications.
  DEST=/Applications
  [[ -w "$DEST" ]] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
  [[ -w "$DEST" ]] || { echo "Can't write to /Applications or ~/Applications" >&2; exit 1; }
  rm -rf "$DEST/Tweak.app"
  cp -R "$APP" "$DEST/Tweak.app"
  open "$DEST/Tweak.app"
  echo "Installed to $DEST/Tweak.app and started it"
fi
