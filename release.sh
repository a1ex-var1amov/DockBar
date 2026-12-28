#!/bin/sh
# Builds a signed, notarized DockBar into dist/ and prints how to publish it.
#
# One-time setup (needs an Apple Developer account):
#   1. A "Developer ID Application" certificate in your login keychain.
#   2. Saved notarization credentials:
#        xcrun notarytool store-credentials opencast-notary \
#          --apple-id you@example.com --team-id TEAMID --password <app-specific password>
#
# Env: DEVELOPER_ID    certificate name, found automatically if unset
#      NOTARY_PROFILE  name of the saved credentials (default: opencast-notary, shared with OpenCast)
set -e
cd "$(dirname "$0")"
NOTARY_PROFILE=${NOTARY_PROFILE:-opencast-notary}
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
SIGN=${DEVELOPER_ID:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:.*\)".*/\1/p' | head -1)}
[ -n "$SIGN" ] || { echo "No Developer ID Application certificate found. Set DEVELOPER_ID."; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "Commit or stash your changes first, so the release matches a commit."; exit 1; }
echo "== DockBar $VERSION, signing as $SIGN"

APP=dist/DockBar.app
ZIP=dist/DockBar-$VERSION.zip
rm -rf dist
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
for arch in arm64 x86_64; do
  env -u SDKROOT xcrun --sdk macosx swiftc -O -target "$arch-apple-macos26.0" main.swift Panels.swift Spaces.swift Swipe.swift -o "dist/DockBar-$arch"
done
lipo -create dist/DockBar-arm64 dist/DockBar-x86_64 -output "$APP/Contents/MacOS/DockBar"
rm dist/DockBar-arm64 dist/DockBar-x86_64

codesign --force --options runtime --timestamp --entitlements packaging/DockBar.entitlements -s "$SIGN" "$APP"
codesign --verify --strict "$APP"
"$APP/Contents/MacOS/DockBar" --check

echo "== Notarizing (a few minutes)"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"  # fails here if Apple turned it down
spctl --assess --type execute "$APP"
rm "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
echo
echo "== Publish it:"
echo "gh release create v$VERSION $ZIP --target $(git rev-parse HEAD) --title \"DockBar $VERSION\" --generate-notes"
echo
echo "== Then save this as Casks/dockbar.rb in the tap:"
sed -e "s/^  version \".*\"/  version \"$VERSION\"/" -e "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" packaging/dockbar.rb
