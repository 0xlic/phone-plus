#!/bin/bash
# 사용자 심볼(assets/symbol-*.png)로 macOS 아이콘을 다시 만든다. 사용: ./assets/make_icons.sh
#   앱 아이콘(녹색 심볼 + 흰 둥근 사각형): icon.png, AppIcon.icns, docs/images/icon.png
#   메뉴 막대: status-body.png / status-waves.png — 모양 마스크. 앱이 몸체는 메뉴 막대 글자색, 전파는 상태색으로 칠한다
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
A="$ROOT/assets"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 앱 아이콘
swift "$A/compose_icon.swift" "$A/symbol-green.png" "$A/icon.png"
mkdir "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
    sips -z $s $s "$A/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) "$A/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$A/AppIcon.icns"
sips -z 256 256 "$A/icon.png" --out "$ROOT/docs/images/icon.png" >/dev/null

# Mac 메뉴 막대 마스크 (18pt의 4배)
swift "$A/tint_symbol.swift" "$A/symbol-gray.png" "$A/status-body.png" FFFFFF none 72
swift "$A/tint_symbol.swift" "$A/symbol-gray.png" "$A/status-waves.png" none FFFFFF 72

echo "아이콘 생성 완료"
