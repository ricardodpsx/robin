#!/usr/bin/env bash
# Builds the app and zips it for a GitHub release: build/Robin-<version>-arm64.zip (+ .sha256)
#   ./package.sh && gh release create v<version> build/Robin-<version>-arm64.zip*
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
ZIP="Robin-$VERSION-arm64.zip"
codesign --verify --strict build/Robin.app
rm -f build/Robin-*.zip*
ditto -c -k --keepParent build/Robin.app "build/$ZIP"
(cd build && shasum -a 256 "$ZIP" > "$ZIP.sha256")
echo "Packaged build/$ZIP"
