#!/bin/bash
# 打包拖拽安装版 DiskWatch DMG(含 Applications 软链接)
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
APP="DiskWatch.app"
DMG="DiskWatch-${VERSION}-rc.dmg"

if [ ! -d "$APP" ]; then
    echo "未找到 $APP，先执行 build-app.sh..."
    bash build-app.sh
fi

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

cp -R "$APP" "$STAGE/$APP"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
hdiutil create \
    -volname "DiskWatch" \
    -srcfolder "$STAGE" \
    -ov \
    -format UDZO \
    "$DMG"

echo "已生成 $DMG"
echo "大小:$(du -sh "$DMG" | cut -f1)"
echo "SHA-256:$(shasum -a 256 "$DMG" | awk '{print $1}')"
