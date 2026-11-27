"""把 FUTO 滑动数据集（swipe.futo.org，MIT 许可）转成测试平台的记录格式，用来评测识别器。

FUTO 的坐标按三行字母区归一化到 0–1：x × 10、y × 3 就是我们“键宽 = 1”的键盘坐标
（已核对：e 在 2.5、a 在 1.0、b 在 (6.0, 2.5)，与 KeyboardLayout 一致）。
注意：数据是手机上用手指滑的，不是触控板。

用法：python3 scripts/futo-to-sessions.py <test.jsonl> <输出.jsonl> [抽样条数] [随机种子]
同一 session 里相邻、间隔 20 秒内的上一个词记为 context（上下文）。
"""
import json
import random
import re
import sys

src, out_path = sys.argv[1], sys.argv[2]
n = int(sys.argv[3]) if len(sys.argv) > 3 else 3000
seed = int(sys.argv[4]) if len(sys.argv) > 4 else 1

rows = []
for line in open(src, encoding="utf-8"):
    o = json.loads(line)
    rows.append((o["session"], o["timestamp"], o["word"].lower(), o["data"]))
rows.sort(key=lambda r: (r[0], r[1]))

items = []
prev = None
for sess, ts, word, data in rows:
    ctx = None
    if prev and prev[0] == sess and ts - prev[1] < 20000 and re.fullmatch(r"[a-z]+", prev[2]):
        ctx = prev[2]
    prev = (sess, ts, word)
    if not re.fullmatch(r"[a-z]+", word) or len(data) < 3:
        continue
    t0 = data[0]["t"]
    pts = [[round(d["x"] * 10, 3), round(d["y"] * 3, 3), d["t"] - t0] for d in data]
    items.append((word, ctx, pts))

random.seed(seed)
sample = random.sample(items, min(n, len(items)))
with open(out_path, "w", encoding="utf-8") as out:
    out.write(json.dumps({"type": "session", "set": "FUTO swipe-1 test", "mode": "calibration", "language": "EN"}) + "\n")
    for word, ctx, pts in sample:
        o = {"type": "stroke", "language": "EN", "points": pts, "candidates": [], "label": word}
        if ctx:
            o["context"] = ctx
        out.write(json.dumps(o) + "\n")
print(f"共 {len(items)} 条可用，抽样写出 {len(sample)} 条，其中带上下文 {sum(1 for s in sample if s[1])} 条")
