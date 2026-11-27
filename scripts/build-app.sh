#!/bin/bash
# Builds ScanToMac.app into build/ and signs it.
# SIGN_IDENTITY: codesign identity (default: the first "Developer ID Application" one, else ad hoc).
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/ScanToMac"

APP=build/ScanToMac.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ScanToMac"
cp Resources/Info.plist "$APP/Contents/Info.plist"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
IDENTITY="${IDENTITY:--}"
# A stable signature keeps the firewall and local-network permissions across rebuilds.
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
echo "Built $APP (signed with: $IDENTITY)"
