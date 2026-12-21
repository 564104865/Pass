#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
old="${1:-$HOME/Applications/Pass.app}"
id="$(plutil -extract CFBundleIdentifier raw "$old/Contents/Info.plist")"
[[ "$id" == *.pass && "$id" != io.passapp.Pass ]] || { echo "Expected a legacy Pass.app" >&2; exit 1; }
.build/Pass.app/Contents/MacOS/Pass --migrate-from "$id"
