#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
bin="$(swift build -c release --show-bin-path)"
app=.build/Pass.app
mkdir -p "$app/Contents/"{MacOS,Resources}
install -m 755 "$bin/Pass" "$app/Contents/MacOS/Pass"
cp Assets/AppIcon.icns "$app/Contents/Resources/"
cp scripts/Info.plist "$app/Contents/"
strip -S "$app/Contents/MacOS/Pass"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
