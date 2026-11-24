#!/bin/zsh
# Standalone checks (no XCTest): pure rules, the IOProc renderer and DDC packets, compiled with swiftc.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
xcrun swiftc -Onone -parse-as-library -swift-version 6 \
  Tests/MixerChecks.swift App/Model/ProcessPaths.swift App/Audio/TapRenderer.swift App/Display/DDCPacket.swift \
  -o "$OUT/MixerChecks"
"$OUT/MixerChecks"
