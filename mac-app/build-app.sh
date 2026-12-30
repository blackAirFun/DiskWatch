#!/bin/bash
# 在 Mac 上运行:编译并组装 Universal Binary 的 DiskWatch.app(arm64 + x86_64)
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --arch arm64 --arch x86_64

BIN=""
if [ -f ".build/apple/Products/Release/DiskWatch" ]; then
    BIN=".build/apple/Products/Release/DiskWatch"
elif [ -f ".build/release/DiskWatch" ]; then
    BIN=".build/release/DiskWatch"
else
    echo "错误: 未找到编译产物 DiskWatch" >&2
    exit 1
fi

APP="DiskWatch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DiskWatch"
cp Info.plist "$APP/Contents/Info.plist"
if [ -f "Resources/AppIcon.icns" ]; then
    cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

# 本地自用临时签名(ad-hoc); 陌生人下载会被 Gatekeeper 拦截, 见 README 说明
codesign --force --deep --sign - "$APP"

echo "已生成 $APP (v0.2.0 RC)"
echo "架构:$(lipo -info "$APP/Contents/MacOS/DiskWatch")"
echo "大小:$(du -sh "$APP" | cut -f1)"
echo "运行:open $APP   (菜单栏会出现一个硬盘图标)"
