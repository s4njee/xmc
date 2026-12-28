#!/bin/bash
# Build a signed disk image in build/. Usage: scripts/release.sh VERSION
#
#   SIGN_IDENTITY="Developer ID Application: …"   without it, the app is signed ad hoc: for testing
#   NOTARY_PROFILE=name                           made once with: xcrun notarytool store-credentials
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?Usage: scripts/release.sh VERSION}"
IDENTITY="${SIGN_IDENTITY:--}"
[ -d Vendor/ffmpeg/lib ] || { echo "Build Vendor/ffmpeg first: Homebrew's FFmpeg is GPL and must not be shipped" >&2; exit 1; }
scripts/build-app.sh release
APP=build/xmc.app
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $(date +%Y%m%d%H%M)" "$APP/Contents/Info.plist"
scripts/collect-licenses.sh "$APP/Contents/Resources/Licenses"
if otool -L "$APP/Contents/MacOS/xmc" "$APP"/Contents/XPCServices/*/Contents/MacOS/XMCDecoder "$APP"/Contents/Frameworks/*.dylib | grep -q /opt/homebrew; then echo "The app still depends on Homebrew" >&2; exit 1; fi

# Every binary must run on the oldest system we claim to support.
CLAIMED="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")"; OLDEST="$CLAIMED"
for file in "$APP/Contents/MacOS/xmc" "$APP"/Contents/Frameworks/*.dylib; do
  [ -L "$file" ] && continue
  needs="$(otool -l "$file" | awk '/minos/ {print $2; exit}')"
  OLDEST="$(printf '%s\n%s\n' "$needs" "$OLDEST" | sort -V | tail -1)"
done
if [ "$OLDEST" != "$CLAIMED" ]; then
  /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $OLDEST" "$APP/Contents/Info.plist"
  for info in "$APP"/Contents/XPCServices/*/Contents/Info.plist; do /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $OLDEST" "$info"; done
  echo "WARNING: this build needs macOS $OLDEST instead of $CLAIMED, because of libraries taken from Homebrew" >&2
fi

# Symbols, to make sense of crash reports later. They stay out of the disk image.
dsymutil "$APP/Contents/MacOS/xmc" "$APP/Contents/XPCServices/dev.xmc.player.decoder-1.xpc/Contents/MacOS/XMCDecoder" -o "build/xmc-$VERSION.dSYM" 2>/dev/null
stamp=(--timestamp); [ "$IDENTITY" = - ] && stamp=(--timestamp=none)
for lib in "$APP"/Contents/Frameworks/*.dylib; do
  [ -L "$lib" ] || codesign --force --options runtime "${stamp[@]}" --sign "$IDENTITY" "$lib"
done
for service in "$APP"/Contents/XPCServices/*.xpc; do
  kind="$(basename "$service" .xpc)"; kind="${kind#dev.xmc.player.}"
  codesign --force --options runtime "${stamp[@]}" --entitlements "scripts/${kind%-*}.entitlements" --sign "$IDENTITY" "$service"
done
codesign --force --options runtime "${stamp[@]}" --entitlements scripts/entitlements.plist --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
DMG="build/xmc-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "xmc $VERSION" -srcfolder "$STAGE" -format ULFO "$DMG"
if [ "$IDENTITY" != - ]; then
  codesign --timestamp --sign "$IDENTITY" "$DMG"
  if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
  else
    echo "Not notarized: set NOTARY_PROFILE" >&2
  fi
else
  echo "Signed ad hoc: other Macs will refuse to open it" >&2
fi
echo "Built $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' ')), SHA-256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
