#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/paneo-tests.XXXXXXXX")"
trap 'if [[ "$TMP" == /*/paneo-tests.* && -d "$TMP" ]]; then rm -rf -- "$TMP"; fi' EXIT
awk '/^\/\/ MARK: - Executable entry point$/ { exit } { print }' "$ROOT/mac/main.swift" > "$TMP/AppController.swift"
swiftc -swift-version 5 -parse-as-library "$TMP/AppController.swift" "$ROOT/mac/"{AndroidAppIcons,AppShortcuts,Mirror,Panel,Permission,PhoneSettings,Phones,ProjectionResetButton,ProjectionWindowMonitor,ScreenWindowSize,Setup,Update}.swift "$ROOT/mac/Tests/PhoneProfiles.swift" -o "$TMP/test"
"$TMP/test"
