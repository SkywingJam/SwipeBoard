#!/bin/zsh
# 打包成 build/SwipeBoard.app（无 Dock 图标，菜单栏常驻）。
# 用法：scripts/build-app.sh [--open]
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product SwipeBoard
APP=build/SwipeBoard.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SwipeBoard "$APP/Contents/MacOS/SwipeBoard"
cp Resources/words-en.txt "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.swipeboard</string>
  <key>CFBundleName</key><string>SwipeBoard</string>
  <key>CFBundleExecutable</key><string>SwipeBoard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
# 本机没有开发者证书，先用临时签名。每次重新打包签名都会变，系统会把辅助功能授权当成新 App，需要重新勾选。
codesign --force --sign - "$APP"
echo "已生成 $APP"
if [[ "${1:-}" == "--open" ]]; then open "$APP" --args --show; fi
