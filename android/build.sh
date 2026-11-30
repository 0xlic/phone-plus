#!/usr/bin/env bash
set -euo pipefail

mode="${1:-}"
if [[ $# -gt 1 || ( $# -eq 1 && "$mode" != --check ) ]]; then
    echo "Usage: $0 [--check]" >&2
    exit 2
fi

here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
platform="$sdk/platforms/android-34/android.jar"
d8="$sdk/build-tools/34.0.0/d8"
output="$here/../assets/android-icon-reader.jar"
if [[ -n "${JAVA_HOME:-}" ]]; then
    export PATH="$JAVA_HOME/bin:$PATH"
fi

if [[ ! -r "$platform" || ! -x "$d8" ]]; then
    echo 'Install Android SDK Platform 34 and Build Tools 34.0.0 (set ANDROID_SDK_ROOT if needed).' >&2
    exit 1
fi
if ! command -v javac >/dev/null || ! command -v jar >/dev/null; then
    echo 'Install JDK 17 or later (set JAVA_HOME if needed).' >&2
    exit 1
fi

# Use a private temporary directory, removed only after confirming its absolute path.
tmp_root="$(cd -- "${TMPDIR:-/tmp}" && pwd -P)"
build="$(mktemp -d "$tmp_root/phone-plus-icon-reader.XXXXXXXX")"
if [[ "$build" != "$tmp_root"/phone-plus-icon-reader.* || ! -d "$build" || -L "$build" ]]; then
    echo 'Unexpected temporary build path.' >&2
    exit 1
fi
trap 'rm -rf -- "${build:?}"' EXIT
mkdir "$build/classes" "$build/dex"

javac --release 8 -encoding UTF-8 -g:none -classpath "$platform" -d "$build/classes" \
    "$here/src/com/lichen/phoneplus/IconReader.java"
"$d8" --release --min-api 23 --lib "$platform" --output "$build/dex" \
    "$build/classes/com/lichen/phoneplus/IconReader.class"

# One uncompressed entry, a fixed timestamp, and no manifest (the entrypoint is an app_process class).
TZ=UTC jar --create --no-manifest --no-compress --date=2000-01-01T00:00:00Z \
    --file "$build/android-icon-reader.jar" -C "$build/dex" classes.dex
if [[ "$mode" == --check ]]; then
    if ! cmp -s "$build/android-icon-reader.jar" "$output"; then
        echo 'Bundled Android icon reader differs from rebuilt JAR; run android/build.sh.' >&2
        exit 1
    fi
    echo 'Bundled Android icon reader matches the reproducible build.'
else
    cp "$build/android-icon-reader.jar" "$output"
    echo "Built $output"
fi
