#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/paneo-fs-tests.XXXXXXXX")"
trap 'if [[ "$TMP" == /*/paneo-fs-tests.* && -d "$TMP" ]]; then rm -rf -- "$TMP"; fi' EXIT
source "$ROOT/mac/sources.sh"
swiftc -swift-version 5 -parse-as-library "${APP_SOURCES[@]}" "$ROOT/mac/Tests/FileSystemTests.swift" -o "$TMP/test-fs"
"$TMP/test-fs"
