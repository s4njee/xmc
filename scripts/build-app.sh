#!/bin/bash
# Build build/xmc.app. Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product xmc
swift build -c "$CONFIG" --product XMCDecoder
PRODUCTS="$(swift build -c "$CONFIG" --show-bin-path)"
APP=build/xmc.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
[ -f build/AppIcon.icns ] || swift scripts/make-icon.swift build/AppIcon.icns
cp build/AppIcon.icns "$APP/Contents/Resources/"
cp "$PRODUCTS/xmc" "$APP/Contents/MacOS/xmc"
cp scripts/Info.plist "$APP/Contents/Info.plist"
if [ -d Vendor/ffmpeg/lib ]; then
  cp -R Vendor/ffmpeg/lib/*.dylib "$APP/Contents/Frameworks/"
  install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/xmc"
  for lib in "$APP"/Contents/Frameworks/*.dylib; do [ -L "$lib" ] || codesign --force --sign - "$lib"; done
else
  echo "Note: linked against Homebrew's GPL FFmpeg. For development only, not for distribution."
fi
if [ -d Vendor/libass/lib ]; then
  cp -R Vendor/libass/lib/*.dylib "$APP/Contents/Frameworks/"
fi
# The service that reads and decodes files, without and with the network. Every film gets a new
# process, and macOS starts each service only every 10 seconds, so there are several copies.
for name in decoder-1 decoder-2 decoder-3 decoder-4 network-decoder-1 network-decoder-2; do
  XPC="$APP/Contents/XPCServices/dev.xmc.player.$name.xpc"
  mkdir -p "$XPC/Contents/MacOS"
  cp "$PRODUCTS/XMCDecoder" "$XPC/Contents/MacOS/"
  cp scripts/Service-Info.plist "$XPC/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.xmc.player.$name" "$XPC/Contents/Info.plist"
  [ ! -d Vendor/ffmpeg/lib ] || install_name_tool -add_rpath @executable_path/../../../../Frameworks "$XPC/Contents/MacOS/XMCDecoder"
  codesign --force --sign - --entitlements "scripts/${name%-*}.entitlements" "$XPC"
done
codesign --force --sign - "$APP"
echo "Built $APP"
