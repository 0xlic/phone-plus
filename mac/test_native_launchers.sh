#!/bin/bash
# Exercise packaging and explicit installation without touching /Applications or ADB.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Paneo.app"
HELPERS="$APP/Contents/Helpers"
INSTALLER="$HELPERS/paneo-native-installer"
PB=/usr/libexec/PlistBuddy
PKG=com.example.android
NAME='示例应用 & 测试'
TMP="$(mktemp -d "${TMPDIR:-/tmp}/paneo-launcher-test.XXXXXXXX")"
trap 'if [[ "$TMP" == /*/paneo-launcher-test.* && -d "$TMP" ]]; then rm -rf -- "$TMP"; fi' EXIT
DIR="$TMP/Paneo"
LAUNCHER="$DIR/$NAME.app"
PLIST="$LAUNCHER/Contents/Info.plist"

expect_failure() {
    if "$@"; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}

[[ "$("$PB" -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "$APP/Contents/Info.plist")" == paneo ]]
[[ "$("$PB" -c 'Print :PhonePlusSupportsDeviceLaunch' "$APP/Contents/Info.plist")" == true ]]
host_icon="$("$PB" -c 'Print :CFBundleIconFile' "$APP/Contents/Info.plist")"
cmp "$APP/Contents/Resources/$host_icon" "$ROOT/assets/AppIcon.icns"
notifier="$HELPERS/Paneo Notifications.app"
notifier_plist="$notifier/Contents/Info.plist"
[[ "$("$PB" -c 'Print :CFBundleIdentifier' "$notifier_plist")" == io.github.0xlic.paneo.notifications ]]
[[ "$("$PB" -c 'Print :CFBundleDisplayName' "$notifier_plist")" == Paneo ]]
[[ "$("$PB" -c 'Print :LSUIElement' "$notifier_plist")" == true ]]
notifier_icon="$("$PB" -c 'Print :CFBundleIconFile' "$notifier_plist")"
cmp "$notifier/Contents/Resources/$notifier_icon" "$APP/Contents/Resources/$host_icon"
notifier_executable="$notifier/Contents/MacOS/$("$PB" -c 'Print :CFBundleExecutable' "$notifier_plist")"
expect_failure "$PB" -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:1' "$APP/Contents/Info.plist"
expect_failure "$PB" -c 'Print :CFBundleURLTypes:1' "$APP/Contents/Info.plist"
codesign --verify --deep --strict "$APP"
for executable in "$APP/Contents/MacOS/paneo" "$INSTALLER" "$HELPERS/paneo-native-launcher" "$notifier_executable"; do
    lipo "$executable" -verify_arch arm64 x86_64
done

args=(--package "$PKG" --name "$NAME" --directory "$DIR")
expect_failure "$INSTALLER" install --package 'com.example.*' --name "$NAME" --directory "$DIR" --icon "$ROOT/assets/icon.png"
expect_failure "$INSTALLER" install --package "$PKG" --name '../escape' --directory "$DIR" --icon "$ROOT/assets/icon.png"
"$INSTALLER" install "${args[@]}" --icon "$ROOT/assets/icon.png"
plutil -lint "$PLIST"
[[ "$("$PB" -c 'Print :CFBundleDisplayName' "$PLIST")" == "$NAME" ]]
[[ "$("$PB" -c 'Print :PhonePlusAndroidPackage' "$PLIST")" == "$PKG" ]]
launcher_exec="$("$PB" -c 'Print :CFBundleExecutable' "$PLIST")"
[[ "$launcher_exec" == paneo-native-launcher ]]
icon_file="$("$PB" -c 'Print :CFBundleIconFile' "$PLIST")"
[[ "$icon_file" == *.icns ]] || icon_file="$icon_file.icns"
[[ -s "$LAUNCHER/Contents/Resources/$icon_file" ]]
lipo "$LAUNCHER/Contents/MacOS/$launcher_exec" -verify_arch arm64 x86_64
codesign --verify --strict "$LAUNCHER"

expect_failure "$INSTALLER" remove --package com.example.other --name "$NAME" --directory "$DIR"
expect_failure "$INSTALLER" install --package com.example.other --name "$NAME" --directory "$DIR" --icon "$ROOT/assets/icon.png"
[[ -f "$PLIST" ]]
printf '%s\n' 'not a PNG' > "$TMP/invalid.png"
expect_failure "$INSTALLER" install "${args[@]}" --icon "$TMP/invalid.png"
codesign --verify --strict "$LAUNCHER"
"$INSTALLER" install "${args[@]}" --icon "$ROOT/assets/AppIcon.icns"
codesign --verify --strict "$LAUNCHER"
other=(--package com.example.other --name '另一应用' --directory "$DIR")
"$INSTALLER" install "${other[@]}" --icon "$ROOT/assets/AppIcon.icns"
"$INSTALLER" remove "${args[@]}"
[[ ! -e "$LAUNCHER" ]]
codesign --verify --strict "$DIR/另一应用.app"
"$INSTALLER" remove "${other[@]}"

# Refuse to replace or delete unrelated applications, including symlinks.
mkdir -p "$LAUNCHER"
touch "$LAUNCHER/sentinel"
expect_failure "$INSTALLER" install "${args[@]}" --icon "$ROOT/assets/icon.png"
expect_failure "$INSTALLER" remove "${args[@]}"
[[ -f "$LAUNCHER/sentinel" ]]
ln -s "$LAUNCHER" "$DIR/alias.app"
expect_failure "$INSTALLER" install --package "$PKG" --name alias --directory "$DIR" --icon "$ROOT/assets/icon.png"
expect_failure "$INSTALLER" remove --package "$PKG" --name alias --directory "$DIR"
[[ -L "$DIR/alias.app" && -f "$LAUNCHER/sentinel" ]]
awk '/^\/\/ MARK: - Executable entry point$/ { exit } { print }' "$ROOT/mac/main.swift" > "$TMP/AppController.swift"
swiftc -swift-version 5 -parse-as-library "$TMP/AppController.swift" \
    "$ROOT/mac/"{AndroidAppIcons,AppShortcuts,Mirror,Panel,Permission,PhoneSettings,Phones,ProjectionResetButton,ProjectionWindowMonitor,ScreenWindowSize,Setup,Update}.swift \
    "$ROOT/mac/Tests/AppShortcutsTests.swift" -o "$TMP/test-mappings"
"$TMP/test-mappings" "$HELPERS/paneo-native-launcher" \
    "$APP/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/DeviceIcon.icns"
echo 'Native launcher packaging and installation checks passed.'
