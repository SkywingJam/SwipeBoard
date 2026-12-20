"""中文打字练习（测试平台的 drill 记录）的成绩和逐笔标注。

用法：
  python3 scripts/typing-report.py [记录文件或文件夹 ...] [--labels 输出文件夹] [--json]
  python3 scripts/typing-report.py --self-check

- 默认读 ~/Library/Application Support/SwipeBoard/sessions（不含子文件夹），只看 mode 为 drill 的记录。
- 按设备（触控板 / 鼠标）、中文方式（zhPath）和题目划分（dev / test）分组汇总：速度、准确率、
  每笔首选对不对、重滑、点拼音候选、退格。
- --labels：把能确定答案的笔写成 `swipecheck --replay` 能读的文件（每个记录一个，文件名不变），
  每笔带 label、labelSource（output / pick / reswipe）和 firstAttempt。
- --self-check：用构造的记录检查标注规则，规则改坏时失败。

标注规则（只用记录里的题目、每笔输出和测试平台自己输入框的内容）：
- 每笔滑动前，看输入框里已上屏的字是不是题目的开头，以及系统拼音正在拼的字母（marked）是不是
  接下来的拼音。都对得上时这笔“在正轨上”。
- 在正轨上且输出的拼音正好接上、停在音节边界：答案就是输出（output）。
- 输出不对，但随后在拼音候选里点了对的那个：答案是点的那个（pick）。
- 输出不对，下一笔在同一位置重滑并且对了：答案是重滑的输出（reswipe）。重滑可能只滑了原来的一部分，
  这类答案可以按 labelSource 单独筛掉。
- 其余（上屏了错字之后、拼音和题目对不上）不标注，只计入成绩。
"""
import json
import os
import sys
from collections import defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LEX = os.path.join(ROOT, "Resources", "pinyin-zh.txt")
DEFAULT_DIR = os.path.expanduser("~/Library/Application Support/SwipeBoard/sessions")
BACKSPACE = "⌫"


def load_syllables():
    syl = set()
    for line in open(LEX, encoding="utf-8"):
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 3 and any(len(w) == 1 for w in parts[2].split("/")):
            syl.add(parts[0])
    return syl


SYLLABLES = None


def split_syllables(py, n):
    """把一个词的拼音切成 n 个音节（和 make-typing-corpus.py 相同的规则）。"""
    memo = {}

    def go(i, k):
        if (i, k) in memo:
            return memo[(i, k)]
        r = None
        if i == len(py):
            r = [] if k == 0 else None
        elif k > 0:
            for j in range(min(len(py), i + 6), i, -1):
                if py[i:j] in SYLLABLES:
                    rest = go(j, k - 1)
                    if rest is not None:
                        r = [py[i:j]] + rest
                        break
        memo[(i, k)] = r
        return r

    return go(0, n)


class Target:
    """一道题：汉字、拼音字母串，以及第 k 个字之前的字母数。"""

    def __init__(self, text, pinyin):
        self.text = text
        words = pinyin.split()
        syl = []
        pos = 0
        # 按字数切词：题目的拼音按词用空格隔开，汉字按词连写，逐词对齐。
        lengths = self._word_lengths(text, words)
        for w, n in zip(words, lengths):
            parts = split_syllables(w, n) if n else None
            if parts is None:
                raise ValueError(f"{text}：{w} 切不成 {n} 个音节")
            syl += parts
            pos += n
        self.letters = "".join(syl)
        self.offset = [0]
        for s in syl:
            self.offset.append(self.offset[-1] + len(s))
        self.ends = set(self.offset)

    @staticmethod
    def _word_lengths(text, words):
        # 每个词的字数：在剩余汉字里找能切成该词拼音的最短前缀。
        lengths, rest = [], len(text)
        for i, w in enumerate(words):
            left = len(words) - i - 1
            for n in range(1, rest - left + 1):
                if split_syllables(w, n) is not None:
                    lengths.append(n)
                    rest -= n
                    break
            else:
                lengths.append(0)
        if rest != 0 and lengths:
            lengths[-1] += rest
        return lengths

    def fits(self, committed, marked):
        """已上屏的字和正在拼的字母是否还在题目上；在的话返回接下来可以接的字母串。"""
        if not self.text.startswith(committed):
            return None
        rest = self.letters[self.offset[len(committed)]:]
        return rest[len(marked):] if rest.startswith(marked) else None

    def accepts(self, committed, marked, s):
        rest = self.fits(committed, marked)
        if rest is None or not s or not rest.startswith(s):
            return False
        return self.offset[len(committed)] + len(marked) + len(s) in self.ends


def letters(s):
    return "".join(ch for ch in s.lower() if "a" <= ch <= "z")


def analyze(rows):
    """一个 drill 记录 → (汇总, 带标注的笔画行)。"""
    header = next((r for r in rows if r.get("type") == "session"), {})
    prompts, submits = {}, []
    strokes = []           # 每笔：dict
    taps = picks = backspaces = 0
    pick_index = defaultdict(int)
    cur, committed, marked = None, "", ""
    tried = set()          # (题号, 已上屏字数, 拼写中字母)：这个位置滑过没有
    for r in rows:
        t = r.get("type")
        if t == "prompt":
            cur = r["index"]
            prompts[cur] = Target(r["text"], r.get("pinyin") or "")
            committed, marked = "", ""
        elif cur is None:
            continue
        elif t == "text":
            committed, marked = r.get("committed", ""), letters(r.get("marked", ""))
        elif t == "stroke" and r.get("language") == "中":
            target = prompts[cur]
            s = r.get("committed") or ""
            key = (cur, len(committed), marked)
            on_track = target.fits(committed, marked) is not None
            st = {"row": r, "prompt": cur, "out": s, "key": key, "onTrack": on_track,
                  "ok": target.accepts(committed, marked, s), "first": on_track and key not in tried,
                  "label": None, "source": None}
            if st["ok"]:
                st["label"], st["source"] = s, "output"
            elif on_track:
                # 上一笔在同一位置没滑对，这笔对了：上一笔的答案按这笔算。
                pass
            if on_track:
                prev = next((p for p in reversed(strokes) if p["prompt"] == cur), None)
                if st["ok"] and prev and prev["key"] == key and prev["label"] is None and prev["onTrack"]:
                    prev["label"], prev["source"] = s, "reswipe"
                tried.add(key)
            strokes.append(st)
            marked += letters(s)
        elif t == "pick":
            picks += 1
            pick_index[r.get("index", -1)] += 1
            last = next((p for p in reversed(strokes) if p["prompt"] == cur), None)
            if last and last["onTrack"] and not last["ok"]:
                c0, m0 = last["key"][1], last["key"][2]
                alt = letters(r.get("text", ""))
                if prompts[cur].accepts(prompts[cur].text[:c0], m0, alt):
                    last["label"], last["source"] = alt, "pick"
        elif t == "tap":
            taps += 1
            if r.get("key") == BACKSPACE:
                backspaces += 1
        elif t == "submit":
            submits.append(r)
    first = [s for s in strokes if s["first"] and s["label"]]
    chars = sum(len(s["target"]) for s in submits)
    seconds = sum(s.get("seconds", 0) for s in submits)
    errors = sum(s.get("editDistance", 0) for s in submits)
    summary = {
        "set": header.get("set"), "split": header.get("split"), "device": header.get("device", "unknown"),
        "zhPath": header.get("zhPath", "system-pinyin"), "corpus": header.get("corpus"),
        "items": len(submits), "auto": sum(1 for s in submits if s.get("auto")),
        "skipped": sum(1 for r in rows if r.get("type") == "skip"),
        "chars": chars, "seconds": round(seconds, 1), "errors": errors,
        "strokes": len(strokes), "onTrack": sum(s["onTrack"] for s in strokes),
        "labeled": sum(1 for s in strokes if s["label"]),
        "bySource": {k: sum(1 for s in strokes if s["source"] == k) for k in ("output", "pick", "reswipe")},
        "firstLabeled": len(first), "firstTop1": sum(1 for s in first if s["out"] == s["label"]),
        "firstTop3": sum(1 for s in first if s["label"] in [c.get("text") for c in s["row"].get("candidates", [])[:3]]),
        "reswipes": sum(1 for s in strokes if s["onTrack"] and not s["first"]),
        "picks": picks, "pickIndex": dict(sorted(pick_index.items())), "taps": taps, "backspaces": backspaces,
    }
    labeled_rows = []
    for s in strokes:
        if s["label"]:
            row = dict(s["row"])
            row.update({"label": s["label"], "labelSource": s["source"], "firstAttempt": s["first"]})
            labeled_rows.append(row)
    return header, summary, labeled_rows


def read(path):
    return [json.loads(l) for l in open(path, encoding="utf-8") if l.strip()]


def pct(a, b):
    return f"{a / b * 100:.1f}%" if b else "—"


def report(summaries):
    groups = defaultdict(list)
    for s in summaries:
        groups[(s["device"], s["zhPath"], s["split"])].append(s)
    for (device, path, split), ss in sorted(groups.items(), key=lambda kv: tuple(str(x) for x in kv[0])):
        tot = {k: sum(s[k] for s in ss) for k in ("items", "auto", "skipped", "chars", "seconds", "errors", "strokes",
                                                   "onTrack", "labeled", "firstLabeled", "firstTop1", "firstTop3",
                                                   "reswipes", "picks", "backspaces")}
        speed = tot["chars"] / tot["seconds"] * 60 if tot["seconds"] else 0
        print(f"\n== 设备 {device} · {path} · {split}：{len(ss)} 轮")
        print(f"  速度 {speed:.1f} 字/分钟，准确率 {pct(max(0, tot['chars'] - tot['errors']), tot['chars'])}"
              f"（{tot['chars']} 字，{tot['seconds']:.0f} 秒，错 {tot['errors']} 处），"
              f"完成 {tot['items']} 条（自动 {tot['auto']}），跳过 {tot['skipped']}")
        print(f"  滑动 {tot['strokes']} 笔，在正轨上 {tot['onTrack']}，有答案 {tot['labeled']}；"
              f"每个位置的第一笔 {tot['firstLabeled']} 笔，首选对 {pct(tot['firstTop1'], tot['firstLabeled'])}，"
              f"前 3 {pct(tot['firstTop3'], tot['firstLabeled'])}")
        print(f"  重滑 {tot['reswipes']} 笔，点拼音候选 {tot['picks']} 次，退格 {tot['backspaces']} 次")
        for s in ss:
            sp = s["chars"] / s["seconds"] * 60 if s["seconds"] else 0
            print(f"    {s['file']}  {s['set']}  {sp:.1f} 字/分钟  首选 {pct(s['firstTop1'], s['firstLabeled'])}")


def self_check():
    """构造记录，检查标注规则。"""
    global SYLLABLES
    SYLLABLES = load_syllables()

    def stroke(out, cands=None):
        return {"type": "stroke", "language": "中", "points": [[0, 0, 0], [1, 1, 10]], "committed": out,
                "candidates": [{"text": c} for c in (cands or [out])]}

    rows = [
        {"type": "session", "mode": "drill", "set": "t", "split": "dev", "device": "mouse"},
        {"type": "prompt", "index": 0, "text": "周末综艺推荐", "pinyin": "zhoumo zongyi tuijian"},
        stroke("zhoumo"),                                         # 0 对
        {"type": "text", "committed": "", "marked": "zhou mo"},
        stroke("zhongyi", ["zhongyi", "zongyi"]),                 # 1 错，随后点了第 2 个
        {"type": "pick", "index": 1, "text": "zongyi"},
        {"type": "text", "committed": "", "marked": "zhou mo zong yi"},
        {"type": "text", "committed": "周末综艺", "marked": ""},
        stroke("tuijia"),                                         # 2 错：不停在音节边界
        {"type": "text", "committed": "周末综艺", "marked": "tui jia"},
        {"type": "tap", "key": BACKSPACE}, {"type": "tap", "key": BACKSPACE},
        {"type": "text", "committed": "周末综艺", "marked": ""},
        stroke("tuijian"),                                        # 3 重滑对了，2 的答案是 tuijian
        {"type": "text", "committed": "周末综艺推荐", "marked": ""},
        {"type": "submit", "index": 0, "target": "周末综艺推荐", "typed": "周末综艺推荐", "seconds": 6.0,
         "editDistance": 0, "auto": True},
        {"type": "prompt", "index": 1, "text": "今天天气", "pinyin": "jintian tianqi"},
        stroke("jintian"),
        {"type": "text", "committed": "金天", "marked": ""},       # 上屏错字
        stroke("tianqi"),                                         # 5 不在正轨上，不标注
        {"type": "text", "committed": "金天", "marked": "tian qi"},
    ]
    _, summ, labeled = analyze(rows)
    got = [(r["committed"], r["label"], r["labelSource"], r["firstAttempt"]) for r in labeled]
    want = [("zhoumo", "zhoumo", "output", True), ("zhongyi", "zongyi", "pick", True),
            ("tuijia", "tuijian", "reswipe", True), ("tuijian", "tuijian", "output", False),
            ("jintian", "jintian", "output", True)]
    checks = [
        ("标注", got == want, got),
        ("首选", (summ["firstLabeled"], summ["firstTop1"]) == (4, 2), (summ["firstLabeled"], summ["firstTop1"])),
        ("前 3", summ["firstTop3"] == 3, summ["firstTop3"]),
        ("重滑", summ["reswipes"] == 1, summ["reswipes"]),
        ("正轨", summ["onTrack"] == 5, summ["onTrack"]),
        ("退格", summ["backspaces"] == 2, summ["backspaces"]),
    ]
    bad = [c for c in checks if not c[1]]
    for name, ok, val in checks:
        print(f"{'通过' if ok else '失败'}：{name} {'' if ok else val}")
    return 1 if bad else 0


def main(argv):
    global SYLLABLES
    if "--self-check" in argv:
        return self_check()
    SYLLABLES = load_syllables()
    out_dir = None
    if "--labels" in argv:
        i = argv.index("--labels")
        out_dir = argv[i + 1]
        argv = argv[:i] + argv[i + 2:]
    as_json = "--json" in argv
    paths = [a for a in argv if not a.startswith("--")] or [DEFAULT_DIR]
    files = []
    for p in paths:
        if os.path.isdir(p):
            files += [os.path.join(p, n) for n in sorted(os.listdir(p)) if n.endswith(".jsonl")]
        else:
            files.append(p)
    summaries = []
    for f in files:
        rows = read(f)
        header = next((r for r in rows if r.get("type") == "session"), {})
        if header.get("mode") != "drill":
            continue
        header, summ, labeled = analyze(rows)
        summ["file"] = os.path.basename(f)
        summaries.append(summ)
        if out_dir and labeled:
            os.makedirs(out_dir, exist_ok=True)
            with open(os.path.join(out_dir, os.path.basename(f)), "w", encoding="utf-8") as o:
                for r in [header] + labeled:
                    o.write(json.dumps(r, ensure_ascii=False, sort_keys=True) + "\n")
    if as_json:
        print(json.dumps(summaries, ensure_ascii=False, indent=1))
    elif not summaries:
        print("没有找到练习记录（mode 为 drill）")
    else:
        report(summaries)
        if out_dir:
            print(f"\n有答案的笔画写到 {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
