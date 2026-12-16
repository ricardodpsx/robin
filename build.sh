#!/usr/bin/env bash
# Builds build/Robin.app with swiftc directly (no SwiftPM needed).
# Set SIGN_IDENTITY="Apple Development: …" to keep macOS permissions across rebuilds
# (with ad-hoc signing macOS may re-ask for Screen Recording/Mic after each build).
set -euo pipefail
cd "$(dirname "$0")"

APP=build/Robin.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" build

# Workaround for Command Line Tools 16.x shipping a duplicate swift/module.modulemap
# ("redefinition of module 'SwiftBridging'"): hide it via a VFS overlay.
EXTRA=()
DUP=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
if [[ -f "$DUP" && -f "$(dirname "$DUP")/bridging.modulemap" ]]; then
  : > build/empty.modulemap
  cat > build/overlay.yaml <<EOF
{"version":0,"case-sensitive":"false","roots":[{"type":"directory","name":"$(dirname "$DUP")","contents":[{"type":"file","name":"module.modulemap","external-contents":"$PWD/build/empty.modulemap"}]}]}
EOF
  EXTRA=(-vfsoverlay build/overlay.yaml -Xcc -ivfsoverlay -Xcc build/overlay.yaml)
fi

swiftc -O -swift-version 5 -target arm64-apple-macos15.0 "${EXTRA[@]}" \
  -framework ScreenCaptureKit -framework Speech -framework Carbon -framework PDFKit \
  Sources/Robin/*.swift -o "$APP/Contents/MacOS/Robin"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
echo "Built $APP — run: open $APP"
