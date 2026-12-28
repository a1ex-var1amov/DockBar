#!/bin/sh
# Builds DockBar into ~/Applications (start at login needs a permanent home) and runs its self-check.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/DockBar.app"
mkdir -p "$APP"/Contents/MacOS
cp Info.plist "$APP/Contents/Info.plist"
env -u SDKROOT xcrun --sdk macosx swiftc -O -target "$(uname -m)-apple-macos26.0" main.swift Panels.swift Spaces.swift Swipe.swift -o "$APP/Contents/MacOS/DockBar"
# A fixed certificate keeps macOS permissions across rebuilds; without one every build looks like a new app.
SIGN=$(security find-identity -p codesigning | awk '/"DockBar Signing"/{print $2; exit}')
codesign --force -s "${SIGN:--}" "$APP"
"$APP/Contents/MacOS/DockBar" --check
