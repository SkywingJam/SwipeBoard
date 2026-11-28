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
cp Resources/words-en.txt Resources/pinyin-zh.txt Resources/bigrams-en.txt "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.skywingjam.swipeboard</string>
  <key>CFBundleName</key><string>SwipeBoard</string>
  <key>CFBundleExecutable</key><string>SwipeBoard</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>${SWIPEBOARD_VERSION:-0.1.0}</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M%S)</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
</dict>
</plist>
PLIST
# 优先用本机自签名证书“SwipeBoard Dev”签名：签名身份绑定证书，重新打包后辅助功能授权仍然有效。
# 没有这个证书时退回临时签名，那样每次打包都要重新授权。证书的建法见 docs/development.md。
if security find-certificate -c "SwipeBoard Dev" >/dev/null 2>&1; then
  codesign --force --sign "SwipeBoard Dev" "$APP"
else
  echo "警告：没找到 SwipeBoard Dev 证书，改用临时签名"
  codesign --force --sign - "$APP"
fi
echo "已生成 $APP"
if [[ "${1:-}" == "--open" ]]; then open "$APP" --args --show; fi
