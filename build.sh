#!/bin/bash
# Builds Peek.app in ./build. Needs only the Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

# Peek uses Apple's SpeechAnalyzer, which needs macOS 26.
major="$(sw_vers -productVersion | cut -d. -f1)"
if (( major < 26 )); then
  echo "Peek needs macOS 26 or later (this Mac has $(sw_vers -productVersion))." >&2
  exit 1
fi

swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/Peek"

APP="build/Peek.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Peek"
cp Resources/Info.plist "$APP/Contents/Info.plist"
strip -x "$APP/Contents/MacOS/Peek"

# macOS ties Accessibility and Screen Recording permission to the signature.
# An ad-hoc signature changes on every build, so permissions would reset each
# time. Use a stable identity when one exists: SIGN_ID, else a local
# certificate named "Peek Local Signing", else ad-hoc.
if [[ -z "${SIGN_ID:-}" ]] && security find-identity -p codesigning 2>/dev/null | grep -q "Peek Local Signing"; then
  SIGN_ID="Peek Local Signing"
fi
if [[ -n "${SIGN_ID:-}" ]]; then
  codesign --force --deep --sign "$SIGN_ID" "$APP"
  echo "Signed with: $SIGN_ID"
else
  # Ad-hoc, but identified by bundle ID instead of this build's hash, so
  # permissions granted once carry over to the next local build.
  codesign --force --deep --sign - -r='designated => identifier "dev.peek.app"' "$APP"
  echo "Signed ad-hoc, identified as dev.peek.app"
fi

echo "Built $APP ($(du -sh "$APP" | cut -f1))"
[[ "${1:-}" == "--run" ]] && { pkill -x Peek 2>/dev/null || true; open "$APP"; }
