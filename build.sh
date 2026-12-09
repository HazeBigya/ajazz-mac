#!/bin/bash
# Builds "build/Ajazz Battery Monitor.app" (ad-hoc signed). Requires Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Ajazz Battery Monitor.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O Sources/*.swift -o "$APP/Contents/MacOS/AjazzBatteryMonitor"
cp Info.plist "$APP/Contents/Info.plist"

# App icon: draw 1024px master, scale into an iconset, pack as .icns
swift make-icon.swift build/icon.png
SET="build/AppIcon.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) build/icon.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$SET"

codesign --force --sign - "$APP"
echo "Built $APP"
