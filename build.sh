#!/bin/sh
# Builds DockBar into ~/Applications (start at login needs a permanent home) and runs its self-check.
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/DockBar.app"
mkdir -p "$APP"/Contents/MacOS
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.dockbar</string>
<key>CFBundleName</key><string>DockBar</string>
<key>CFBundleExecutable</key><string>DockBar</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSAppleEventsUsageDescription</key><string>Shows the current song, lets you pause or skip it, and empties the Trash.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Shows your events and next meeting in the bar.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Lists recent files when you open this folder from the bar.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Lists recent files when you open this folder from the bar.</string>
<key>NSDesktopFolderUsageDescription</key><string>Lists recent files when you open this folder from the bar.</string>
<key>LSUIElement</key><true/>
</dict></plist>
P
env -u SDKROOT xcrun --sdk macosx swiftc -O -target "$(uname -m)-apple-macos26.0" main.swift Panels.swift Spaces.swift Swipe.swift -o "$APP/Contents/MacOS/DockBar"
# A fixed certificate keeps macOS permissions across rebuilds; without one every build looks like a new app.
SIGN=$(security find-identity -p codesigning | awk '/"DockBar Signing"/{print $2; exit}')
codesign --force -s "${SIGN:--}" "$APP"
"$APP/Contents/MacOS/DockBar" --check
