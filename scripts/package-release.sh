#!/bin/zsh
# 打包发布用的压缩包：dist/SwipeBoard-<版本>-<架构>.zip 和它的 SHA-256。
# 用法：scripts/package-release.sh 0.1.0
# 用本机的“SwipeBoard Dev”自签名证书签名（同一张证书签的各个版本，用户更新后辅助功能授权不用重来）。
# 没有 Apple 开发者账号，不做公证：别人下载后第一次打开要在“系统设置 → 隐私与安全性”里点“仍要打开”。
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${1:?用法：scripts/package-release.sh 版本号}
security find-certificate -c "SwipeBoard Dev" >/dev/null 2>&1 || { echo "没有 SwipeBoard Dev 证书，发布包必须用它签名"; exit 1; }
SWIPEBOARD_VERSION=$VERSION scripts/build-app.sh
ARCH=$(lipo -archs build/SwipeBoard.app/Contents/MacOS/SwipeBoard | tr ' ' '-')
mkdir -p dist
ZIP=dist/SwipeBoard-$VERSION-$ARCH.zip
rm -f "$ZIP"
# ditto 保留签名和扩展属性（zip 命令会弄坏签名）。
ditto -c -k --keepParent build/SwipeBoard.app "$ZIP"
shasum -a 256 "$ZIP" | tee "$ZIP.sha256"
echo "已生成 $ZIP"
