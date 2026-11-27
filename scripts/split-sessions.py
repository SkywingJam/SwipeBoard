"""把测试平台的采样记录按笔画固定分成调参集（train）和评测集（test），写进评测数据文件夹。

用法：python3 scripts/split-sessions.py [记录文件夹] [评测数据文件夹]
- 记录文件夹默认 ~/Library/Application Support/SwipeBoard/sessions（不含 selftest 子文件夹）。
- 评测数据文件夹默认 $SWIPEBOARD_EVAL_DIR，没设时 ~/Working Bench/SwipeBoard-data。

只处理采样（calibration）记录：只有它们的每一笔带正确答案。每一笔按“文件名 + 笔序号”的哈希分组，
约一半进 test，所以划分是固定的：重跑脚本、加了新记录，已有笔画的归属都不变。
输出 user/train/<文件名>、user/test/<文件名>，每个文件保留原来的 session 行和这一组的笔画。
打字测试（typing）记录原样复制到 user/typing/，只用来统计打字速度。
"""
import hashlib
import json
import os
import shutil
import sys

src = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/Library/Application Support/SwipeBoard/sessions")
dst = sys.argv[2] if len(sys.argv) > 2 else os.environ.get(
    "SWIPEBOARD_EVAL_DIR", os.path.expanduser("~/Working Bench/SwipeBoard-data"))


def bucket(name, index):
    h = hashlib.sha256(f"{name}#{index}".encode()).digest()
    return "test" if h[0] % 2 == 0 else "train"


counts = {"train": 0, "test": 0, "typing": 0}
for sub in ("user/train", "user/test", "user/typing"):
    os.makedirs(os.path.join(dst, sub), exist_ok=True)

for name in sorted(os.listdir(src)):
    path = os.path.join(src, name)
    if not name.endswith(".jsonl") or not os.path.isfile(path):
        continue
    lines = [l for l in open(path, encoding="utf-8").read().splitlines() if l.strip()]
    rows = [json.loads(l) for l in lines]
    header = next((r for r in rows if r.get("type") == "session"), None)
    if header is None:
        continue
    if header.get("mode") != "calibration":
        shutil.copy(path, os.path.join(dst, "user/typing", name))
        counts["typing"] += 1
        continue
    groups = {"train": [], "test": []}
    i = 0
    for line, r in zip(lines, rows):
        if r.get("type") == "stroke" and r.get("label"):
            groups[bucket(name, i)].append(line)
            i += 1
    for g, strokes in groups.items():
        if strokes:
            with open(os.path.join(dst, "user", g, name), "w", encoding="utf-8") as f:
                f.write("\n".join([json.dumps(header, ensure_ascii=False, sort_keys=True)] + strokes) + "\n")
            counts[g] += len(strokes)

print(f"调参集 {counts['train']} 笔，评测集 {counts['test']} 笔，打字测试 {counts['typing']} 个文件 → {dst}")
