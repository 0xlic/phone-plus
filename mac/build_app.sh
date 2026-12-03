#!/bin/bash
# "Paneo.app"(메뉴 막대 앱)을 dist/ 에 만든다. 사용: ./mac/build_app.sh
# 서명: Developer ID가 있으면 그것으로(알림·권한이 다시 빌드해도 유지), 없으면 ad-hoc.
#       다른 인증서를 쓰려면 SIGN_ID="..." ./mac/build_app.sh
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="Paneo"
EXECUTABLE="paneo"
APP="$ROOT/dist/$NAME.app"
# Preserve the bundle identity across the rename (preferences, permissions and existing launchers).
BUNDLE_ID="io.github.0xlic.phone-plus"

rm -rf "$APP"
HELPERS="$APP/Contents/Helpers"
NOTIFIER="$HELPERS/Paneo Notifications.app"
NOTIFIER_EXECUTABLE="paneo-notifications"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" \
    "$NOTIFIER/Contents/MacOS" "$NOTIFIER/Contents/Resources"
# Universal (Apple silicon + Intel)
TMP="$(mktemp -d "${TMPDIR:-/tmp}/paneo-build.XXXXXXXX")"
trap 'if [[ "$TMP" == /*/paneo-build.* && -d "$TMP" ]]; then rm -rf -- "$TMP"; fi' EXIT
for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos13" \
        "$ROOT/mac/main.swift" "$ROOT/mac/Setup.swift" "$ROOT/mac/Mirror.swift" "$ROOT/mac/ScreenWindowSize.swift" "$ROOT/mac/ProjectionResetButton.swift" "$ROOT/mac/ProjectionWindowMonitor.swift" "$ROOT/mac/Update.swift" "$ROOT/mac/Panel.swift" "$ROOT/mac/Permission.swift" "$ROOT/mac/Phones.swift" "$ROOT/mac/PhoneSettings.swift" "$ROOT/mac/AppShortcuts.swift" "$ROOT/mac/AndroidAppIcons.swift" -o "$TMP/$arch"
    swiftc -O -swift-version 5 -target "$arch-apple-macos13" \
        "$ROOT/mac/NativeLauncher/Installer.swift" -o "$TMP/installer-$arch"
    swiftc -O -swift-version 5 -target "$arch-apple-macos13" \
        "$ROOT/mac/NativeLauncher/Launcher.swift" -o "$TMP/launcher-$arch"
    swiftc -O -swift-version 5 -parse-as-library -target "$arch-apple-macos13" \
        "$ROOT/mac/NativeLauncher/Notifications.swift" -o "$TMP/notifier-$arch"
done
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$APP/Contents/MacOS/$EXECUTABLE"
lipo -create "$TMP/installer-arm64" "$TMP/installer-x86_64" -output "$HELPERS/paneo-native-installer"
lipo -create "$TMP/launcher-arm64" "$TMP/launcher-x86_64" -output "$HELPERS/paneo-native-launcher"
lipo -create "$TMP/notifier-arm64" "$TMP/notifier-x86_64" -output "$NOTIFIER/Contents/MacOS/$NOTIFIER_EXECUTABLE"
cp "$ROOT/assets/AppIcon.icns" "$NOTIFIER/Contents/Resources/"
cat > "$NOTIFIER/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>io.github.0xlic.paneo.notifications</string>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleExecutable</key><string>$NOTIFIER_EXECUTABLE</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF
cp "$ROOT/assets/AppIcon.icns" "$ROOT/assets/interface-phone.png" "$ROOT/assets/android-icon-reader.jar" "$APP/Contents/Resources/"
swift "$ROOT/assets/compose_icon.swift" --device "$ROOT/assets/interface-phone.png" "$TMP"
iconutil -c icns "$TMP/DeviceIcon.iconset" -o "$APP/Contents/Resources/DeviceIcon.icns"
cp "$ROOT"/assets/sidebar-icons/sidebar-*.png "$APP/Contents/Resources/"
# 메뉴 막대 상태 아이콘 마스크 (assets/make_icons.sh)
cp "$ROOT/assets/status-body.png" "$ROOT/assets/status-dot.png" "$APP/Contents/Resources/"

# 내장 scrcpy 번들 (HiDPI --flex-display 포함). 없으면 tools/build_scrcpy.sh 로 생성
# 코드 서명 규칙상 실행 파일·dylib는 Contents/Helpers/scrcpy/, 데이터 파일은 Contents/Resources/scrcpy/ 에 분리 배치
HOST_ARCH="$(uname -m)"
SCRCPY_BUNDLE="${SCRCPY_BUNDLE:-$ROOT/.build/scrcpy-bundle/$HOST_ARCH}"
if [ -z "${SKIP_BUNDLED_SCRCPY:-}" ]; then
    if [ ! -x "$SCRCPY_BUNDLE/scrcpy" ] || [ ! -f "$SCRCPY_BUNDLE/scrcpy-server" ]; then
        "$ROOT/tools/build_scrcpy.sh"
    fi
    mkdir -p "$HELPERS/scrcpy" "$APP/Contents/Resources/scrcpy"
    cp "$SCRCPY_BUNDLE/scrcpy" "$HELPERS/scrcpy/scrcpy"
    ditto "$SCRCPY_BUNDLE/lib" "$HELPERS/scrcpy/lib"
    cp "$SCRCPY_BUNDLE/scrcpy-server" "$SCRCPY_BUNDLE/paneo-scrcpy.json" "$SCRCPY_BUNDLE/NOTICE.txt" \
        "$APP/Contents/Resources/scrcpy/"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key><string>8</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>$EXECUTABLE</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>PhonePlusSupportsDeviceLaunch</key><true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>CFBundleURLName</key><string>$BUNDLE_ID.android-launch</string>
            <key>CFBundleURLSchemes</key><array><string>paneo</string></array>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>$BUNDLE_ID.projection-app</string>
            <key>UTTypeConformsTo</key><array><string>public.data</string></array>
        </dict>
    </array>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>ko</string><string>ja</string><string>zh-Hans</string><string>zh-Hant</string></array>
    <!-- 앱이 띄운 adb 서버가 같은 Wi-Fi의 휴대폰에 붙으려면 로컬 네트워크 권한이 필요 -->
    <key>NSLocalNetworkUsageDescription</key>
    <string>Needed to find your phone on Wi-Fi and reconnect wireless debugging.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_adb-tls-connect._tcp</string>
        <string>_adb-tls-pairing._tcp</string>
        <string>_adb._tcp</string>
    </array>
</dict>
</plist>
EOF

# 언어: macOS가 이 lproj들 중에서 고른다 (없는 언어는 영어). 권한 안내문(InfoPlist.strings)과 앱 화면이 같은 규칙
# 한국어·영어 화면 문구는 코드 안에, 일본어·중국어는 assets/i18n/<lang>.strings → <lang>.lproj/App.strings
mkdir -p "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/ko.lproj"
echo '"NSLocalNetworkUsageDescription" = "Needed to find your phone on Wi-Fi and reconnect wireless debugging.";' > "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
echo '"NSLocalNetworkUsageDescription" = "무선 디버깅 중인 휴대폰을 찾고 다시 연결하기 위해 로컬 네트워크 접근이 필요합니다.";' > "$APP/Contents/Resources/ko.lproj/InfoPlist.strings"
for lang in ja zh-Hans zh-Hant; do
    mkdir -p "$APP/Contents/Resources/$lang.lproj"
    cp "$ROOT/assets/i18n/$lang.strings" "$APP/Contents/Resources/$lang.lproj/App.strings"
    cp "$ROOT/assets/i18n/$lang.InfoPlist.strings" "$APP/Contents/Resources/$lang.lproj/InfoPlist.strings"
done

SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
if [ -n "$SIGN_ID" ]; then
    if [ -d "$HELPERS/scrcpy" ]; then
        for lib in "$HELPERS/scrcpy/lib/"*.dylib; do
            [ -f "$lib" ] && codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$lib"
        done
        codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$HELPERS/scrcpy/scrcpy"
    fi
    for helper in "$HELPERS/paneo-native-installer" "$HELPERS/paneo-native-launcher" "$NOTIFIER"; do
        codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$helper"
    done
    codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP" 2>/dev/null \
        || codesign --force --options runtime --sign "$SIGN_ID" "$APP"
    echo "서명: $SIGN_ID"
else
    if [ -d "$HELPERS/scrcpy" ]; then
        for lib in "$HELPERS/scrcpy/lib/"*.dylib; do
            [ -f "$lib" ] && codesign --force -s - "$lib"
        done
        codesign --force -s - "$HELPERS/scrcpy/scrcpy"
    fi
    for helper in "$HELPERS/paneo-native-installer" "$HELPERS/paneo-native-launcher" "$NOTIFIER"; do
        codesign --force -s - "$helper"
    done
    codesign --force -s - --identifier "$BUNDLE_ID" "$APP"
    echo "서명: ad-hoc (Developer ID 없음)"
fi
touch "$APP"
echo "빌드 완료: $APP"

# 공증(선택): NOTARY_PROFILE=<notarytool 키체인 프로필> ./mac/build_app.sh
# 배포용: 받은 사람이 Gatekeeper 경고 없이 열 수 있다 (※ 공증해도 macOS 기본 알림 문제는 그대로 — TROUBLESHOOTING)
if [ -n "$NOTARY_PROFILE" ]; then
    ZIP="$ROOT/dist/$EXECUTABLE-$(defaults read "$APP/Contents/Info" CFBundleShortVersionString)-mac.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm -f "$ZIP" && ditto -c -k --keepParent "$APP" "$ZIP"
    spctl -a -vv "$APP" 2>&1 | head -2
    echo "공증 완료: $APP (배포용 zip: $ZIP)"
fi

# 이 Mac에 설치(선택): INSTALL=1 ./mac/build_app.sh — 실행 중인 앱을 끄고 /Applications 앱을 바꾼 뒤 다시 연다.
# 빌드 폴더의 앱은 지운다: 그 자리에 앱 파일이 남아 있으면 시스템 설정 › 로컬 네트워크 목록에 같은 앱이 하나 더 보인다 (TROUBLESHOOTING)
if [ -n "$INSTALL" ]; then
    DEST="/Applications/$NAME.app"
    for legacy in "/Applications/Phone Plus.app" "/Applications/phone-plus.app"; do
        if [ -e "$legacy" ]; then
            echo "Quit and move the old $legacy to Trash in Finder before installing Paneo." >&2
            exit 1
        fi
    done
    osascript -e "quit app id \"$BUNDLE_ID\"" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "$DEST/Contents/MacOS/" >/dev/null || break; sleep 0.5; done
    rm -rf "$DEST" && ditto "$APP" "$DEST" && rm -rf "$APP"
    open "$DEST"
    echo "설치: $DEST (빌드 폴더의 앱은 지움)"
fi
