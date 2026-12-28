#!/bin/sh
# Builds a signed DockBar into dist/ and prints how to publish it.
#
# With a "Developer ID Application" certificate (paid Apple Developer account) it also notarizes,
# so the app opens without a warning. That needs saved credentials, once:
#   xcrun notarytool store-credentials dockbar-notary \
#     --apple-id you@example.com --team-id TEAMID --password <app-specific password>
# Without one it uses the self-signed "DockBar Signing" certificate described in the README, and
# macOS asks people to approve the app in System Settings.
#
# Env: NOTARY_PROFILE  name of the saved credentials (default: dockbar-notary)
set -e
cd "$(dirname "$0")"
NOTARY_PROFILE=${NOTARY_PROFILE:-dockbar-notary}
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
SIGN=$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/{print $2; exit}')
NOTARIZE=$SIGN
# Self-signed certificates only show up without -v.
[ -n "$SIGN" ] || SIGN=$(security find-identity -p codesigning | awk '/"DockBar Signing"/{print $2; exit}')
[ -n "$SIGN" ] || { echo "No signing certificate found. The README says how to create \"DockBar Signing\"."; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "Commit or stash your changes first, so the release matches a commit."; exit 1; }
echo "== DockBar $VERSION, $([ -n "$NOTARIZE" ] && echo "Developer ID, notarized" || echo "self-signed, not notarized")"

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

codesign --force --options runtime ${NOTARIZE:+--timestamp} --entitlements packaging/DockBar.entitlements -s "$SIGN" "$APP"
codesign --verify --strict "$APP"
"$APP/Contents/MacOS/DockBar" --check

ditto -c -k --keepParent "$APP" "$ZIP"
if [ -n "$NOTARIZE" ]; then
  echo "== Notarizing (a few minutes)"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"  # fails here if Apple turned it down
  spctl --assess --type execute "$APP"
  rm "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
fi

SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
echo
echo "== Publish it:"
echo "gh release create v$VERSION $ZIP --target $(git rev-parse HEAD) --title \"DockBar $VERSION\" --generate-notes"
echo
echo "== Then save this as Casks/dockbar.rb in the tap:"
sed -e "s/^  version \".*\"/  version \"$VERSION\"/" -e "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" packaging/dockbar.rb
