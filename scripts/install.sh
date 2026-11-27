#!/bin/bash
# Builds ScanToMac, installs it to /Applications and (re)starts it.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/build-app.sh
pkill -x ScanToMac 2>/dev/null || true
rm -rf /Applications/ScanToMac.app
cp -R build/ScanToMac.app /Applications/
open /Applications/ScanToMac.app
echo "Installed /Applications/ScanToMac.app"
