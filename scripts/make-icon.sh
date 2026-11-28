#!/bin/zsh
# 生成 App 图标 Resources/AppIcon.icns 和 README 用的 docs/images/icon.png（画法在 make-icon.swift）。
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
swiftc -O -o "$TMP/make-icon" scripts/make-icon.swift
"$TMP/make-icon" "$TMP"
iconutil -c icns "$TMP/AppIcon.iconset" -o Resources/AppIcon.icns
sips -Z 256 "$TMP/icon-1024.png" --out docs/images/icon.png >/dev/null
echo "已生成 Resources/AppIcon.icns、docs/images/icon.png"
