#!/bin/bash
# Offline integration test. Neither opens any app nor targets /Applications.
set -euo pipefail

SOURCE="$(cd "$(dirname "$0")" && pwd -P)"
TEMP="$(mktemp -d /private/tmp/paneo-native-tests.XXXXXX)"
cleanup() {
    case "$TEMP" in
        /private/tmp/paneo-native-tests.??????)
            if [ -d "$TEMP" ] && [ ! -L "$TEMP" ] && [ "$(cd "$TEMP" && pwd -P)" = "$TEMP" ]; then
                /bin/rm -rf -- "$TEMP"
            fi
            ;;
    esac
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
reject() {
    if "$@" >"$TEMP/rejection.log" 2>&1; then fail "unexpected success: $*"; fi
}

# Exercise helper discovery from the packaged layout, not the working directory.
HELPERS="$TEMP/Paneo.app/Contents/Helpers"
mkdir -p "$HELPERS" "$TEMP/测试位置"
INSTALLER="$HELPERS/paneo-native-installer"
LAUNCHER="$HELPERS/paneo-native-launcher"
arch="$(uname -m)"
for program in Installer Launcher; do
    if [ "$program" = Installer ]; then output="$INSTALLER"; else output="$LAUNCHER"; fi
    xcrun swiftc -warnings-as-errors -O -swift-version 5 -target "$arch-apple-macos13" "$SOURCE/$program.swift" -o "$output"
done
cd "$TEMP/测试位置"

PNG='测试 & 图标.png'
# 2×3 RGBA PNG (also exercises resizing and transparency).
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAYAAAC56t6BAAAAFElEQVR4nGNoX3/yf2hCQQMDBgMAwN4N6ob8ECwAAAAASUVORK5CYII=' \
    | /usr/bin/base64 -D > "$PNG"
DIR='指定目录 Paneo'
PACKAGE='com.example.test_app'
NAME='示例 & "应用"'
APP="$DIR/$NAME.app"
PLIST="$APP/Contents/Info.plist"
ICON="$APP/Contents/Resources/AppIcon.icns"

help_text="$("$INSTALLER" --help)"
[[ "$help_text" == *paneo-native-installer* && "$help_text" == *'/Applications/Paneo'* ]] || fail 'installer help'

install() { "$INSTALLER" install --package "$1" --name "$2" --icon "$3" --directory "$DIR"; }
remove() { "$INSTALLER" remove --package "$1" --name "$2" --directory "$DIR"; }
plist() { /usr/bin/plutil -extract "$1" raw -o - "$PLIST"; }

remove "$PACKAGE" "$NAME"
[ ! -e "$DIR" ] || fail 'remove created a destination directory'
install "$PACKAGE" "$NAME" "$PNG"
/usr/bin/plutil -lint "$PLIST"
[ "$(plist CFBundleName)" = "$NAME" ] || fail 'CFBundleName'
[ "$(plist CFBundleDisplayName)" = "$NAME" ] || fail 'CFBundleDisplayName'
[ "$(plist CFBundleIdentifier)" = 'io.github.0xlic.phone-plus.android.com.example.test-app' ] || fail 'CFBundleIdentifier'
[ "$(plist PhonePlusAndroidPackage)" = "$PACKAGE" ] || fail 'PhonePlusAndroidPackage'
[ "$(plist CFBundleExecutable)" = 'paneo-native-launcher' ] || fail 'CFBundleExecutable'
[ "$(plist CFBundlePackageType)" = 'APPL' ] || fail 'CFBundlePackageType'
[ "$(plist CFBundleIconFile)" = 'AppIcon.icns' ] || fail 'CFBundleIconFile'
[ "$(plist LSUIElement)" = 'true' ] || fail 'LSUIElement'
[ -x "$APP/Contents/MacOS/paneo-native-launcher" ] || fail 'launcher is not executable'
/usr/bin/codesign --verify --strict "$APP"
/usr/bin/iconutil -c iconset -o "$TEMP/decoded.iconset" "$ICON"
[ -f "$TEMP/decoded.iconset/icon_512x512@2x.png" ] || fail 'no 1024-pixel icon resource'

cp "$ICON" icon.icns
install "$PACKAGE" "$NAME" icon.icns
[ "$(plist CFBundleExecutable)" = 'paneo-native-launcher' ] || fail 'updated bundle executable'
cmp icon.icns "$ICON"
/usr/bin/codesign --verify --strict "$APP"

# A signed bundle with the same ownership metadata but the old executable
# name must be treated as unrelated and left intact by both actions.
LEGACY_NAME='Legacy'
LEGACY_APP="$DIR/$LEGACY_NAME.app"
LEGACY_PLIST="$LEGACY_APP/Contents/Info.plist"
LEGACY_BIN="$LEGACY_APP/Contents/MacOS/phone-plus-native-launcher"
mkdir -p "$LEGACY_APP/Contents/MacOS" "$LEGACY_APP/Contents/Resources"
cp "$PLIST" "$LEGACY_PLIST"
cp "$LAUNCHER" "$LEGACY_BIN"
cp "$ICON" "$LEGACY_APP/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable phone-plus-native-launcher' "$LEGACY_PLIST"
/usr/bin/codesign --sign - "$LEGACY_APP"
cp -R "$LEGACY_APP" "$TEMP/legacy-original.app"

reject_legacy_change() {
    reject "$@"
    [[ "$(<"$TEMP/rejection.log")" == *"it is not a Paneo launcher for $PACKAGE."* ]] || fail "expected an ownership conflict: $*"
    /usr/bin/diff -r "$TEMP/legacy-original.app" "$LEGACY_APP" || fail "legacy bundle changed: $*"
    [ -x "$LEGACY_BIN" ] || fail 'legacy launcher is no longer executable'
    /usr/bin/codesign --verify --strict "$LEGACY_APP"
}
reject_legacy_change install "$PACKAGE" "$LEGACY_NAME" icon.icns
reject_legacy_change remove "$PACKAGE" "$LEGACY_NAME"

printf '%s\n' 'invalid PNG' > 'broken.png'
reject install "$PACKAGE" "$NAME" broken.png
reject install com.example.other "$NAME" icon.icns
reject remove com.example.other "$NAME"
cmp icon.icns "$ICON"
/usr/bin/codesign --verify --strict "$APP"

mkdir -p "$DIR/Unrelated.app/Contents"
/usr/bin/plutil -create xml1 "$DIR/Unrelated.app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string "$(plist CFBundleIdentifier)" "$DIR/Unrelated.app/Contents/Info.plist"
reject install "$PACKAGE" Unrelated icon.icns
reject remove "$PACKAGE" Unrelated
[ -f "$DIR/Unrelated.app/Contents/Info.plist" ] || fail 'unrelated bundle was removed'

ln -s missing "$DIR/Dangling.app"
ln -s "$NAME.app" "$DIR/Link.app"
mkdir "$DIR/LinkedContents.app"
ln -s "../$NAME.app/Contents" "$DIR/LinkedContents.app/Contents"
mkdir -p "$DIR/LinkedPlist.app/Contents"
ln -s "../../$NAME.app/Contents/Info.plist" "$DIR/LinkedPlist.app/Contents/Info.plist"
for other in Dangling Link LinkedContents LinkedPlist; do
    reject install "$PACKAGE" "$other" icon.icns
    reject remove "$PACKAGE" "$other"
done
[ -L "$DIR/Dangling.app" ] && [ -L "$DIR/Link.app" ] && [ -L "$DIR/LinkedContents.app/Contents" ] \
    && [ -L "$DIR/LinkedPlist.app/Contents/Info.plist" ] || fail 'symlink changed'
ln -s "$DIR" "alternative directory"
reject "$INSTALLER" install --package "$PACKAGE" --name New --icon icon.icns --directory 'alternative directory'
[ ! -e "$DIR/New.app" ] || fail 'followed a destination symlink'

reject install 'com.example.$bad' New icon.icns
reject install $'com.example.app\n' New icon.icns
reject install "$PACKAGE" ../Escape icon.icns
reject install "$PACKAGE" .Hidden icon.icns
reject install "$PACKAGE" $'Accent/\u0301' icon.icns
reject install "$PACKAGE" $'Accent:\u0301' icon.icns
[ ! -e Escape.app ] || fail 'bundle escaped destination'

remove "$PACKAGE" "$NAME"
remove "$PACKAGE" "$NAME"
[ ! -e "$APP" ] || fail 'managed bundle remains'
[ -z "$(compgen -G "$DIR/.paneo-native.*" || true)" ] || fail 'staging files remain'
echo 'Native launcher installer tests passed.'
