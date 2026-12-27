#!/bin/bash
# Build build/xmc.app. Usage: scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product xmc
BIN="$(swift build -c "$CONFIG" --show-bin-path)/xmc"
APP=build/xmc.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
[ -f build/AppIcon.icns ] || swift scripts/make-icon.swift build/AppIcon.icns
cp build/AppIcon.icns "$APP/Contents/Resources/"
cp "$BIN" "$APP/Contents/MacOS/xmc"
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
codesign --force --sign - "$APP"
echo "Built $APP"
