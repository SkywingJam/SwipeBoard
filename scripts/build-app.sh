#!/bin/zsh
# 打包成 build/SwipeBoard.app（无 Dock 图标，菜单栏常驻）。
# 用法：scripts/build-app.sh [--open | --local-qq]，后者仅用于本地验收。
set -euo pipefail
cd "$(dirname "$0")/.."

FINAL=build/SwipeBoard.app
if [[ ${1:-} == --local-qq ]]; then
  FINAL=build/zh-acceptance/SwipeBoard.app
  QQ=local-data/qbqtc.json
  [[ -s "$QQ" ]] || { echo "缺少本地词表 $QQ"; exit 1; }
fi
# 同时编译 App 和用于生成、校验紧凑格式资源的 swipecheck。
if [[ ${1:-} == --local-qq || ${SWIPEBOARD_SERIAL_BUILD:-0} == 1 ]]; then
  swift build -c release -j 1 -Xswiftc -num-threads -Xswiftc 1
else
  swift build -c release -j 4
fi
# 先在 build/.staging 里装好、签好，全部成功后再替换目标包。
mkdir -p "$(dirname "$FINAL")"
APP=build/.staging/SwipeBoard.app
rm -rf build/.staging
trap 'rm -rf build/.staging' EXIT
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SwipeBoard "$APP/Contents/MacOS/SwipeBoard"
# 去掉本地符号表（1.9 MB → 1.1 MB），要在签名之前。
strip -x "$APP/Contents/MacOS/SwipeBoard"
# 词表和二元组从 Resources/*.txt（源头）生成紧凑格式（8.3 MB → 3.0 MB，读入快很多，见 Sources/SwipeCore/PackedData.swift），
# 读回来和文本逐条比对，不一致就失败。
for name in words-en pinyin-zh bigrams-en; do
  .build/release/swipecheck --pack "Resources/$name.txt" "$APP/Contents/Resources/$name.bin"
done
cp Resources/LICENSE.md "$APP/Contents/Resources/"
# 仅复制列出的资源。普通构建和发布脚本均不带本地 QBQTC 统计。
ZH="$APP/Contents/Resources/Chinese"
mkdir -p "$ZH"
cp Resources/Chinese/{Apache-2.0,NOTICE.md} "$ZH/"
# 和上面的词表一样转成紧凑格式，读回来和 JSON 逐条比对（见 Sources/SwipeCore/ChineseTable.swift）。
for name in rime extras search phrases t2ranking; do
  .build/release/swipecheck --pack "Resources/Chinese/$name.json" "$ZH/$name.bin"
done
if [[ ${1:-} == --local-qq ]]; then
  .build/release/swipecheck --pack "$QQ" "$ZH/qbqtc.bin"
fi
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
# 从暂存 App 的资源目录重新加载各份 .bin，和源文件逐条比对。
.build/release/swipecheck --verify-app-resources "$APP" Resources
# 优先用本机自签名证书“SwipeBoard Dev”签名：签名身份绑定证书，重新打包后辅助功能授权仍然有效。
# 没有这个证书时退回临时签名，那样每次打包都要重新授权。证书的建法见 docs/development.md。
if security find-certificate -c "SwipeBoard Dev" >/dev/null 2>&1; then
  codesign --force --sign "SwipeBoard Dev" "$APP"
else
  echo "警告：没找到 SwipeBoard Dev 证书，改用临时签名"
  codesign --force --sign - "$APP"
fi
rm -rf "$FINAL"
mv "$APP" "$FINAL"
rmdir build/.staging
echo "已生成 $FINAL"
if [[ "${1:-}" == "--open" ]]; then open "$FINAL" --args --show; fi
