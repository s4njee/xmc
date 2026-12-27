#!/bin/bash
# Build and run the process isolation prototype. Usage: run.sh FILE BUILD_FOLDER
set -euo pipefail
FILE="$(realpath "$1")"; OUT="$(realpath "$2")"
cd "$(dirname "$0")"
APP="$OUT/Isolation.app"; XPC="$APP/Contents/XPCServices/local.xmc.isolation.service.xpc"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$XPC/Contents/MacOS"
swiftc -O -parse-as-library Shared.swift Host.swift -o "$APP/Contents/MacOS/host"
swiftc -O -parse-as-library Shared.swift Service.swift -o "$XPC/Contents/MacOS/service"
plist() { printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string><key>CFBundleExecutable</key><string>%s</string><key>CFBundlePackageType</key><string>%s</string>%s</dict></plist>' "$@"; }
plist local.xmc.isolation host APPL "" > "$APP/Contents/Info.plist"
plist local.xmc.isolation.service service 'XPC!' '<key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>' > "$XPC/Contents/Info.plist"
printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>' > "$OUT/sandbox.plist"
codesign --force --sign - --entitlements "$OUT/sandbox.plist" "$XPC"
codesign --force --sign - "$APP"
"$APP/Contents/MacOS/host" "$FILE" "$PWD/Host.swift"
