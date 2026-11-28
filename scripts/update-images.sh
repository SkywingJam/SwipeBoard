#!/bin/zsh
# 一键重新生成 README 的配图（docs/images/）。
# 用法：
#   scripts/update-images.sh                # 只生成离屏画的图：横幅（中英）、浅色、中文、高对比（不需要屏幕和权限）
#   scripts/update-images.sh --with-screen  # 另外截一张“跟着输入框”的真实屏幕（要屏幕亮着、有 Brave 或 Chrome，
#                                           # 会打开一个浏览器窗口、临时启动键盘；运行终端要有屏幕录制权限）
# 离屏的图用 SwipeBoard 的 --snapshot / --render-banner 画，只有键盘本身，不含桌面和个人信息。
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=docs/images
mkdir -p "$OUT"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

scripts/build-app.sh >/dev/null
BIN=build/SwipeBoard.app/Contents/MacOS/SwipeBoard
LIGHT=(-NSRequiresAquaSystemAppearance YES)

# 横幅：README 顶部，也可以上传成 GitHub 的社交预览图（仓库 Settings → Social preview，只能网页上传）。
"$BIN" --render-banner "$TMP/banner.png" >/dev/null
"$BIN" --render-banner "$TMP/banner-zh.png" --zh >/dev/null
sips -Z 1280 "$TMP/banner.png" --out "$OUT/banner.png" >/dev/null
sips -Z 1280 "$TMP/banner-zh.png" --out "$OUT/banner-zh.png" >/dev/null

# 键盘截图：轨迹按滑动中的样子画。keyboard / nihao 是合成轨迹能认对的词（hello 会认成 help）。
export SNAP_LIVE_TRAIL=1
"$BIN" --snapshot "$TMP/light.png" keyboard $LIGHT >/dev/null 2>&1
"$BIN" --snapshot "$TMP/chinese.png" nihao --zh --fake-system >/dev/null
SNAP_BIGSCREEN=1 SNAP_HC=1 "$BIN" --snapshot "$TMP/hc.png" keyboard >/dev/null
unset SNAP_LIVE_TRAIL
sips -Z 1200 "$TMP/light.png" --out "$OUT/keyboard-light.png" >/dev/null
sips -Z 1200 "$TMP/chinese.png" --out "$OUT/keyboard-chinese.png" >/dev/null
sips -Z 1200 "$TMP/hc.png" --out "$OUT/keyboard-high-contrast.png" >/dev/null

if [[ "${1:-}" == "--with-screen" ]]; then
  BROWSER=""
  for b in "Brave Browser" "Google Chrome"; do
    [[ -d "/Applications/$b.app" ]] && { BROWSER=$b; break; }
  done
  [[ -n "$BROWSER" ]] || { echo "没有 Brave 或 Chrome，跳过“跟着输入框”截图"; exit 0; }
  # 演示页：一张卡片里一个获得焦点的多行输入框，光标在文字末尾。
  cat > "$TMP/demo.html" <<'HTML'
<!doctype html><meta charset=utf-8><title>Notes</title>
<body style="font:18px -apple-system;background:#f5f5f7;margin:0;padding:60px 0 0 0">
<div style="max-width:620px;margin:0 auto 0 480px;background:#fff;border-radius:14px;padding:24px 28px;box-shadow:0 1px 4px #0001">
<div style="font-weight:600;font-size:20px;margin-bottom:12px">New message</div>
<textarea id=t rows=3 style="width:100%;font:18px -apple-system;border:1px solid #d2d2d7;border-radius:10px;padding:10px;box-sizing:border-box">Typing from the sofa, no keyboard needed</textarea>
</div><script>const t=document.getElementById('t');t.focus();t.setSelectionRange(t.value.length,t.value.length)</script>
HTML
  LOG=$TMP/focus.log
  killall SwipeBoard 2>/dev/null || true
  sleep 0.5
  open -a Finder
  sleep 1
  # -followFocus YES 只对这次运行生效（参数域），不改保存的设置。
  open -n build/SwipeBoard.app --env SWIPEBOARD_FOCUSLOG="$LOG" --args -followFocus YES
  sleep 2.5
  open -a "$BROWSER" "$TMP/demo.html"
  sleep 3.5
  # 按日志里最后一次的输入框和键盘位置（Cocoa 坐标，原点在主屏左下角）算截图范围，换成 screencapture 用的左上角坐标。
  RECT=$(python3 - "$LOG" "$(osascript -e 'tell application "Finder" to get bounds of window of desktop')" <<'PY'
import re, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8") if "输入框" in l and "键盘" in l]
if not lines: sys.exit("日志里没有焦点记录")
nums = lambda key: [float(x) for x in re.search(key + r" \{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}", lines[-1]).groups()]
fx, fy, fw, fh = nums("输入框")
kx, ky, kw, kh = nums("键盘")
screen_h = float(sys.argv[2].split(",")[3])
# 输入框往外扩出卡片（上面的标题、左右的留白），再和键盘合起来，四周留 24 pt。
left = min(fx - 50, kx) - 24
right = max(fx + fw + 50, kx + kw) + 24
top = max(fy + fh + 90, ky + kh) + 24      # Cocoa 坐标里的上边
bottom = min(fy - 40, ky) - 24
print(f"{left:.0f},{screen_h - top:.0f},{right - left:.0f},{top - bottom:.0f}")
PY
)
  screencapture -x -R "$RECT" "$TMP/follow.png"
  killall SwipeBoard 2>/dev/null || true
  open build/SwipeBoard.app
  sips -Z 1000 "$TMP/follow.png" --out "$OUT/follow-text-field.png" >/dev/null
  echo "“跟着输入框”截图：范围 $RECT（浏览器里的演示页可以关掉）"
fi
echo "已更新 $OUT"
