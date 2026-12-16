#!/usr/bin/env bash
# Builds the eval runner from the app's own sources (minus the app entry point) and runs a scenario.
#   evals/run.sh evals/scenarios/backend-interview.json [--speed 1] [--no-judge]
set -euo pipefail
cd "$(dirname "$0")/.."
./build.sh >/dev/null   # also (re)creates build/overlay.yaml when the CLT workaround is needed
EXTRA=()
[[ -f build/overlay.yaml ]] && EXTRA=(-vfsoverlay build/overlay.yaml -Xcc -ivfsoverlay -Xcc build/overlay.yaml)
SRCS=$(ls Sources/Robin/*.swift | grep -v '/main.swift$')
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 "${EXTRA[@]}" \
  -framework ScreenCaptureKit -framework Speech -framework Carbon -framework PDFKit \
  $SRCS evals/main.swift evals/Audio.swift -o evals/robin-eval
[[ "${1:-}" == "--build-only" ]] && exit 0
exec evals/robin-eval "$@"
