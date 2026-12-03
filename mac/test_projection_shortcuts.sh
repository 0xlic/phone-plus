#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/paneo-shortcut-tests.XXXXXXXX")"
trap 'rm -rf "$TMP"' EXIT
source "$ROOT/mac/sources.sh"
swiftc -swift-version 5 -parse-as-library "${APP_SOURCES[@]}" "$ROOT/mac/Tests/ProjectionShortcutsTests.swift" -o "$TMP/test"
"$TMP/test"
cc -std=c11 -Wall -Wextra -Werror $(pkg-config --cflags sdl3) "$ROOT/tools/scrcpy/test_shortcuts.c" -o "$TMP/test-input"
"$TMP/test-input"
