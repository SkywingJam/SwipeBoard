"""把 FUTO 滑动数据集（swipe.futo.org，MIT 许可）转成测试平台的记录格式，用来评测识别器。

FUTO 的坐标按三行字母区归一化到 0–1：x × 10、y × 3 就是我们“键宽 = 1”的键盘坐标
（已核对：e 在 2.5、a 在 1.0、b 在 (6.0, 2.5)，与 KeyboardLayout 一致）。
注意：数据是手机上用手指滑的，不是触控板。

用法：python3 scripts/futo-to-sessions.py <test.jsonl> <输出.jsonl> [抽样条数] [随机种子] [--by-session]
同一 session 里相邻、间隔 20 秒内的上一个词记为 context（上下文）。
--by-session 按会话而不是按笔抽样，要求上下文的句子相同、词序号相邻。
"""
from collections import Counter
import json
import random
import re
import sys

args = [arg for arg in sys.argv[1:] if arg != "--by-session"]
src, out_path = args[:2]
n = int(args[2]) if len(args) > 2 else 3000
seed = int(args[3]) if len(args) > 3 else 1
word_pattern = re.compile(r"[a-z]+")


def records():
    with open(src, encoding="utf-8") as source:
        for line in source:
            yield json.loads(line)


def stroke(word, ctx, data):
    if not word_pattern.fullmatch(word) or len(data) < 3:
        return None
    t0 = data[0]["t"]
    pts = [[round(d["x"] * 10, 3), round(d["y"] * 3, 3), d["t"] - t0] for d in data]
    row = {"type": "stroke", "language": "EN", "points": pts, "candidates": [], "label": word}
    if ctx:
        row["context"] = ctx
    return row


def session_header():
    return {"type": "session", "set": "FUTO swipe-1", "mode": "calibration", "language": "EN"}


def by_session():
    if n <= 0:
        raise ValueError("抽样条数须为正数")
    counts = Counter(r["session"] for r in records()
                     if word_pattern.fullmatch(r["word"].lower()) and len(r["data"]) >= 3)
    order = sorted(counts)
    random.Random(seed).shuffle(order)
    sessions = {}
    remaining = n
    for session in order:
        sessions[session] = []
        remaining -= counts[session]
        if remaining <= 0:
            break
    for r in records():
        if r["session"] in sessions:
            sessions[r["session"]].append(r)

    written = contexts = groups = 0
    with open(out_path, "w", encoding="utf-8") as out:
        for rows in sessions.values():
            out.write(json.dumps(session_header()) + "\n")
            groups += 1
            previous = None
            for r in sorted(rows, key=lambda r: (r["timestamp"], r["id"])):
                ctx = None
                if (previous and previous["sentence"] == r["sentence"]
                        and previous["word_idx"] + 1 == r["word_idx"]
                        and r["timestamp"] - previous["timestamp"] < 20000):
                    ctx = previous["word"].lower()
                row = stroke(r["word"].lower(), ctx, r["data"])
                previous = r if row else None
                if row:
                    out.write(json.dumps(row) + "\n")
                    written += 1
                    contexts += bool(ctx)
                    if written == n:
                        break
            if written == n:
                break
    print(f"抽样写出 {groups} 个会话、{written} 笔，其中带上下文 {contexts} 笔")


if "--by-session" in sys.argv:
    by_session()
    sys.exit()

rows = []
for o in records():
    rows.append((o["session"], o["timestamp"], o["word"].lower(), o["data"]))
rows.sort(key=lambda r: (r[0], r[1]))

items = []
prev = None
for sess, ts, word, data in rows:
    ctx = None
    if prev and prev[0] == sess and ts - prev[1] < 20000 and word_pattern.fullmatch(prev[2]):
        ctx = prev[2]
    prev = (sess, ts, word)
    row = stroke(word, ctx, data)
    if row:
        items.append(row)

random.seed(seed)
sample = random.sample(items, min(n, len(items)))
with open(out_path, "w", encoding="utf-8") as out:
    out.write(json.dumps({"type": "session", "set": "FUTO swipe-1 test", "mode": "calibration", "language": "EN"}) + "\n")
    for row in sample:
        out.write(json.dumps(row) + "\n")
print(f"共 {len(items)} 条可用，抽样写出 {len(sample)} 条，其中带上下文 {sum('context' in r for r in sample)} 条")
