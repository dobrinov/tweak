#!/bin/bash
# Makes the download: Tweak.app signed with a Developer ID, in a disk image that
# Apple has notarized, plus its checksum. Publishes nothing.
#
#   mac/release.sh             build/Tweak-<version>.dmg, notarized
#   mac/release.sh --unsent    the same without sending it to Apple (to check the build)
#
# Notarizing needs an app-specific password (account.apple.com), stored once in
# the keychain. It asks for the password:
#   xcrun notarytool store-credentials tweak --team-id 5ZX3P79WQZ --apple-id <Apple Account>
set -euo pipefail
cd "$(dirname "$0")"
PROFILE="${TWEAK_NOTARY_PROFILE:-tweak}"
IDENTITY="${TWEAK_RELEASE_SIGN:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
[[ -n "$IDENTITY" ]] || { echo "No Developer ID Application certificate in the keychain" >&2; exit 1; }
if [[ "${1:-}" != "--unsent" ]] && ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  echo "No working notarization credentials. Run once: xcrun notarytool store-credentials $PROFILE --team-id 5ZX3P79WQZ --apple-id <Apple Account>" >&2
  exit 1
fi

TWEAK_SIGN=- ./build.sh
APP="build/Tweak.app"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
DMG="build/Tweak-$VERSION.dmg"

# macOS asks to let codesign use the key: don't wait for an answer forever.
sign() { perl -e 'alarm 120; exec @ARGV' codesign --force --timestamp --sign "$IDENTITY" "$@"; }
sign --options runtime --entitlements Tweak.entitlements "$APP"
codesign --verify --strict --deep "$APP"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -ov -volname Tweak -fs HFS+ -format UDZO -srcfolder "$STAGE" "$DMG"
sign "$DMG"

if [[ "${1:-}" == "--unsent" ]]; then
  echo "Built mac/$DMG, not notarized: don't publish it"
  exit 0
fi
xcrun notarytool submit --wait --timeout 30m --keychain-profile "$PROFILE" "$DMG"
xcrun stapler staple -q "$DMG"
spctl --assess --type open --context context:primary-signature "$DMG"
(cd build && shasum -a 256 "Tweak-$VERSION.dmg" > SHA256SUMS.txt)
echo "Ready: mac/$DMG"
