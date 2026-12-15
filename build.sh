#!/bin/bash
# Builds Peek.app in ./build. Needs only the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Peek"

APP="build/Peek.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Peek"
cp Resources/Info.plist "$APP/Contents/Info.plist"
strip -x "$APP/Contents/MacOS/Peek"

# Ad-hoc signature. Use a real "Developer ID" identity via SIGN_ID to keep
# macOS permissions across rebuilds: SIGN_ID="Developer ID Application: You" ./build.sh
codesign --force --deep --sign "${SIGN_ID:--}" "$APP"

echo "Built $APP ($(du -sh "$APP" | cut -f1))"
[[ "${1:-}" == "--run" ]] && { pkill -x Peek 2>/dev/null || true; open "$APP"; }
