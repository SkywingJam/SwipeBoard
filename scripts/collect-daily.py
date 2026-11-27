"""整理日常记录：先列清单给用户过目，确认后分进评测数据仓库。

用法：
  python3 scripts/collect-daily.py                    # 只列清单：每种语言、每种来源各几笔，每个词出现几次
  python3 scripts/collect-daily.py --drop 词1,词2      # 列清单时去掉这些词（--apply 时也不收）
  python3 scripts/collect-daily.py --apply [--drop …]  # 分进评测数据仓库的 daily/train、daily/test，并删掉本机的日常记录

日常记录在 ~/Library/Application Support/SwipeBoard/daily/（App 菜单“记录日常滑动”打开后才有）。
评测数据文件夹默认 $SWIPEBOARD_EVAL_DIR，没设时 ~/Working Bench/SwipeBoard-data。
每一笔按笔画内容（轨迹）的哈希固定分到 train 或 test，约一半一半；文件里的笔画顺序本来就是打乱的。
"""
import collections
import hashlib
import json
import os
import sys

src = os.environ.get("SWIPEBOARD_DAILY_DIR", os.path.expanduser("~/Library/Application Support/SwipeBoard/daily"))
dst = os.environ.get("SWIPEBOARD_EVAL_DIR", os.path.expanduser("~/Working Bench/SwipeBoard-data"))
apply = "--apply" in sys.argv
drop = set()
if "--drop" in sys.argv:
    i = sys.argv.index("--drop")
    drop = {w.strip().lower() for w in sys.argv[i + 1].split(",") if w.strip()}

files = sorted(f for f in os.listdir(src) if f.endswith(".jsonl")) if os.path.isdir(src) else []
if not files:
    sys.exit(f"没有日常记录（{src}）")

strokes = []
for name in files:
    for line in open(os.path.join(src, name), encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        r = json.loads(line)
        if r.get("type") == "stroke":
            strokes.append((name, line, r))

kept = [s for s in strokes if s[2].get("label", "").lower() not in drop]
by_src = collections.Counter((r["language"], r.get("labelSource", "?")) for _, _, r in kept)
words = collections.Counter((r["language"], r["label"]) for _, _, r in kept)

print(f"{len(files)} 个文件，{len(strokes)} 笔，去掉 --drop 的词后 {len(kept)} 笔")
for (lang, source), n in sorted(by_src.items()):
    print(f"  [{lang}] {source}: {n}")
print("\n按词统计（语言、答案、次数）：")
for (lang, label), n in sorted(words.items(), key=lambda x: (x[0][0], -x[1], x[0][1])):
    print(f"  {lang}\t{label}\t{n}")

if not apply:
    print("\n只列了清单。确认没问题后加 --apply；不想收的词用 --drop 词1,词2 去掉。")
    sys.exit(0)

out = {"train": collections.defaultdict(list), "test": collections.defaultdict(list)}
for name, line, r in kept:
    h = hashlib.sha256(json.dumps(r["points"]).encode()).digest()
    out["test" if h[0] % 2 == 0 else "train"][name].append(line)
header = json.dumps({"mode": "daily", "type": "session"})
for group, by_file in out.items():
    d = os.path.join(dst, "daily", group)
    os.makedirs(d, exist_ok=True)
    for name, lines in by_file.items():
        path = os.path.join(d, name)
        existing = []
        if os.path.exists(path):
            existing = [l.strip() for l in open(path, encoding="utf-8") if '"type": "stroke"' in l or '"type":"stroke"' in l]
        with open(path, "w", encoding="utf-8") as f:
            f.write("\n".join([header] + existing + lines) + "\n")
for name in files:
    os.remove(os.path.join(src, name))
print(f"\n已分进 {dst}/daily/（train {sum(len(v) for v in out['train'].values())} 笔，"
      f"test {sum(len(v) for v in out['test'].values())} 笔），本机的日常记录已删除。记得在数据仓库里提交。")
