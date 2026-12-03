#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/paneo-tests.XXXXXXXX")"
trap 'if [[ "$TMP" == /*/paneo-tests.* && -d "$TMP" ]]; then rm -rf -- "$TMP"; fi' EXIT
swiftc -swift-version 5 "$ROOT"/shared/*.swift "$ROOT/shared/Tests/main.swift" -o "$TMP/test-shared"
"$TMP/test-shared"

source "$ROOT/mac/sources.sh"
swiftc -swift-version 5 -parse-as-library "${APP_SOURCES[@]}" "$ROOT/mac/Tests/PhoneProfiles.swift" -o "$TMP/test"
"$TMP/test"
