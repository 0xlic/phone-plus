#!/bin/bash
# Build AppIcon.icns from icon.png and regenerate the vector menu bar masks on macOS.
set -euo pipefail

ASSETS="$(cd -- "$(dirname -- "$0")" && pwd -P)"
TMP_ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd -P)"
TMP="$(mktemp -d "$TMP_ROOT/phone-plus-icons.XXXXXXXX")"
cleanup() {
    local resolved
    resolved="$(cd -- "${TMP:?}" && pwd -P)" || return
    case "$resolved" in
        "$TMP_ROOT"/phone-plus-icons.????????)
            if [[ "$resolved" == "$TMP" ]]; then
                rm -rf -- "$resolved"
                return
            fi
            ;;
    esac
    printf 'Refusing to remove unexpected temporary directory: %s\n' "$resolved" >&2
    return 1
}
trap cleanup EXIT

swift "$ASSETS/compose_icon.swift" "$ASSETS/icon.png" "$TMP"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$TMP/AppIcon.icns"
cp "$TMP/AppIcon.icns" "$TMP/status-body.png" "$TMP/status-waves.png" "$ASSETS/"
printf 'Generated AppIcon.icns, status-body.png and status-waves.png (icon.png unchanged).\n'
