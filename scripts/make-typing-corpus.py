"""把手写的中文打字题库转成测试平台用的 Swift 数据。

用法：python3 scripts/make-typing-corpus.py [--check-overlap 文件...]
- 读 scripts/typing-corpus-zh.txt（格式见文件开头），拼音按词从 Resources/pinyin-zh.txt 查。
- 写 Sources/SwipeBoard/TypingCorpus.swift。
- 读音先查词表（词表的汉字提示每个拼音只列前几个写法，很多单字查不到），查不到时按词表里的片段拼，
  再查不到用 macOS 的汉字转拼音（CFStringTransform）。词表和系统转写不一致、有多种读音、
  按片段拼或只靠系统转写的词都打印出来，人工核对后需要时在题库里写成 词=pinyin。
- 每个词的拼音必须能切成和字数一样多的音节（音节表取自词表里的单字），否则失败。
- --check-overlap：给出别的短语表（空格分词、一行一条），测验轮里和它们完全相同的短语算失败。
"""
import hashlib
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "scripts", "typing-corpus-zh.txt")
LEX = os.path.join(ROOT, "Resources", "pinyin-zh.txt")
OUT = os.path.join(ROOT, "Sources", "SwipeBoard", "TypingCorpus.swift")
HAN = re.compile(r"^[一-鿿]+$")

# 词 → [(在该拼音的写法里排第几, -频次, 拼音)]
readings = {}
syllables = set()
for line in open(LEX, encoding="utf-8"):
    parts = line.rstrip("\n").split("\t")
    if len(parts) < 3:
        continue
    py, freq, words = parts[0], float(parts[1]), parts[2].split("/")
    for rank, w in enumerate(words):
        readings.setdefault(w, []).append((rank, -freq, py))
        if len(w) == 1:
            syllables.add(py)

problems, notes = [], []

SWIFT = r"""
import Foundation
while let l = readLine() {
    let latin = (l.applyingTransform(.mandarinToLatin, reverse: false) ?? "").replacingOccurrences(of: "ü", with: "v")
    let s = latin.applyingTransform(.stripDiacritics, reverse: false) ?? ""
    print(s.lowercased().filter { $0.isLetter })
}
"""


def system_readings(words):
    """macOS 的汉字转拼音，去掉声调和空格，ü 写成 v（和词表一致）。"""
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "latin.swift")
        open(path, "w").write(SWIFT)
        out = subprocess.run(["swift", path], input="\n".join(words) + "\n", capture_output=True,
                             text=True, check=True).stdout.splitlines()
    return dict(zip(words, out))


def split_syllables(py, n):
    """把拼音切成正好 n 个音节，切不出返回 None。"""
    memo = {}

    def go(i, k):
        if (i, k) in memo:
            return memo[(i, k)]
        if i == len(py):
            r = [] if k == 0 else None
        elif k == 0:
            r = None
        else:
            r = None
            for j in range(min(len(py), i + 6), i, -1):
                if py[i:j] in syllables:
                    rest = go(j, k - 1)
                    if rest is not None:
                        r = [py[i:j]] + rest
                        break
        memo[(i, k)] = r
        return r

    return go(0, n)


def lookup(word):
    if word in readings:
        opts = sorted(readings[word])
        distinct = sorted({p for _, _, p in opts})
        if len(distinct) > 1:
            notes.append(f"{word}：多种读音 {distinct}，用 {opts[0][2]}")
        return opts[0][2], "词表"
    # 拆成词表里能找到的片段，片段越少越好。
    best = {0: []}
    for i in range(len(word)):
        if i not in best:
            continue
        for j in range(len(word), i, -1):
            if word[i:j] in readings and (j not in best or len(best[j]) > len(best[i]) + 1):
                best[j] = best[i] + [word[i:j]]
    if len(word) not in best:
        return None, "系统转写"
    pieces = best[len(word)]
    py = "".join(sorted(readings[p])[0][2] for p in pieces)
    return py, "按 " + "+".join(pieces) + " 拼"


tokens = set()
for raw in open(SRC, encoding="utf-8"):
    line = raw.strip()
    if line and not line.startswith("#") and not line.startswith("["):
        for tok in line.removeprefix("段 ").split():
            if "=" not in tok and HAN.match(tok):
                tokens.add(tok)
system = system_readings(sorted(tokens))
checked = set()


def reading(word):
    py, source = lookup(word)
    sys_py = system.get(word, "")
    if word not in checked:
        checked.add(word)
        if py is None:
            notes.append(f"{word}：词表里查不到，用系统转写 {sys_py}")
        elif py != sys_py:
            notes.append(f"{word}：{source}得 {py}，系统转写是 {sys_py}，用 {py}")
        elif source != "词表":
            notes.append(f"{word}：词表里没有整词，{source}成 {py}（和系统转写一致）")
    return py if py is not None else sys_py


rounds = []
for n, raw in enumerate(open(SRC, encoding="utf-8"), 1):
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    m = re.match(r"^\[(\S+) (dev|test)\]$", line)
    if m:
        rounds.append({"name": m.group(1), "split": m.group(2), "phrases": [], "paragraph": []})
        continue
    if not rounds:
        problems.append(f"第 {n} 行：在第一轮之前")
        continue
    para = line.startswith("段 ")
    if para:
        line = line[2:].strip()
    words, pys = [], []
    for tok in line.split():
        word, _, given = tok.partition("=")
        if not HAN.match(word):
            problems.append(f"第 {n} 行：{word} 不全是汉字")
            continue
        py = given or reading(word)
        if py and split_syllables(py, len(word)) is None:
            problems.append(f"第 {n} 行：{word} 的拼音 {py} 切不成 {len(word)} 个音节")
        words.append(word)
        pys.append(py)
    item = ("".join(words), " ".join(pys))
    if para:
        rounds[-1]["paragraph"].append(item)
    else:
        if rounds[-1]["paragraph"]:
            problems.append(f"第 {n} 行：段落之后不能再有短语")
        rounds[-1]["phrases"].append(item)

texts = {}
for r in rounds:
    if not r["phrases"] or not r["paragraph"]:
        problems.append(f"{r['name']}：短语和段落都不能为空")
    for text, _ in r["phrases"] + r["paragraph"]:
        if text in texts:
            problems.append(f"{text}：在 {texts[text]} 和 {r['name']} 里重复")
        texts[text] = r["name"]

if "--check-overlap" in sys.argv:
    other = set()
    for path in sys.argv[sys.argv.index("--check-overlap") + 1:]:
        for l in open(path, encoding="utf-8"):
            t = "".join(re.findall(r"[一-鿿]", l))
            if t:
                other.add(t)
    for r in rounds:
        for text, _ in r["phrases"]:
            if text in other:
                (problems if r["split"] == "test" else notes).append(f"{r['name']}：{text} 和对照表重复")

for s in notes:
    print("注意：" + s)
if problems:
    for s in problems:
        print("错误：" + s)
    sys.exit(1)

digest = hashlib.sha256(open(SRC, "rb").read()).hexdigest()[:12]


def sw(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


out = [
    "// 由 scripts/make-typing-corpus.py 从 scripts/typing-corpus-zh.txt 生成，不要手改。",
    "",
    "extension TestSet {",
    f"    /// 题库文件的 SHA-256 前 12 位，写进记录，换题后旧记录可以区分开。",
    f"    static let drillCorpusVersion = {sw(digest)}",
    "",
    "    /// 金山打字式的中文练习：每轮若干短语，最后一段每句一行。",
    "    static let drillZh: [TestSet] = [",
]
for r in rounds:
    items = r["phrases"] + r["paragraph"]
    out.append(f"        TestSet(name: {sw('中文打字 ' + r['name'])}, mode: .drill, language: \"中\", prompts: zh([")
    for text, py in items:
        out.append(f"            ({sw(text)}, {sw(py)}),")
    out.append(f"        ]), split: {sw(r['split'])}, paragraphStart: {len(r['phrases'])}),")
out += ["    ]", "}", ""]
open(OUT, "w", encoding="utf-8").write("\n".join(out))
chars = sum(len(t) for r in rounds for t, _ in r["phrases"] + r["paragraph"])
print(f"{len(rounds)} 轮，{sum(len(r['phrases']) for r in rounds)} 条短语，"
      f"{sum(len(r['paragraph']) for r in rounds)} 句段落，共 {chars} 字，版本 {digest} → {OUT}")
