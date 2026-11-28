"""生成英文词表 Resources/words-en.txt。

输入（下载地址和许可见 docs/development.md“词表和数据”）：
- wordfreq 英文大词表转成的 TSV（scripts/wordfreq-to-tsv.py 生成；数据 CC BY-SA 4.0）。词频用它：
  它综合了维基、字幕、新闻、书籍、网页、社交媒体，比单一语料更接近平时打字。
- FrequencyWords 的 en_full.txt（OpenSubtitles 2018 字幕词频，CC BY-SA 4.0）：只保留在字幕里出现至少
  MIN_SUBS 次的词，去掉只在网页、书面语里出现的杂词。

只要纯小写字母的词；单字母只留 a 和 i，两字母词只留 TWO_LETTER 里的（语料里大量 lo、nd、rr、de 这类缩写和片段，
会混进连滑结果）。BLOCK 是额外去掉的杂词。按词频取前 LIMIT 个。
以前用网页词频时，还按字幕 / 网页的词频比去掉三四个字母的网页缩写；wordfreq 是多种语料的混合，
这个过滤在 0.005、0.01、0.02 三档都不改变任何评测结果（0.005 去掉的 28 个里有 lmao、tbh、idk 这类
真会打的词），已去掉。
人名地名试过按维基里的大小写比例降权或删掉低频的，合成集没有提升、FUTO 下降，没采用。
输出每行：词<TAB>次数（每十亿词出现次数，取整）。

用法：python3 scripts/make-words-en.py <wordfreq.tsv> <en_full.txt> [LIMIT]
"""
import re
import sys

wf_path, subs_path = sys.argv[1:3]
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 50000
MIN_SUBS = 3

BLOCK = set("nbsp amp aaa bbb ccc xxx xxxx xyz".split())
TWO_LETTER = set("of to in is on by it or be at as an we us if my do no he up so am me go oh ok hi ah eh uh um "
                 "yo ya ye hm ex ox pm id im tv pc uk mr ms dr vs ad ma pa".split())
WORD = re.compile(r"[a-z]+")

wf = {}
for line in open(wf_path, encoding="utf-8"):
    w, c = line.rstrip("\n").split("\t")
    if WORD.fullmatch(w):
        wf[w] = wf.get(w, 0) + int(c)
subs = {}
for line in open(subs_path, encoding="utf-8", errors="ignore"):
    p = line.split()
    if len(p) == 2 and p[1].isdigit() and WORD.fullmatch(p[0]):
        subs[p[0]] = int(p[1])

scored = []
for w, c in wf.items():
    if len(w) == 1 and w not in ("a", "i"):
        continue
    if len(w) == 2 and w not in TWO_LETTER:
        continue
    if w in BLOCK or subs.get(w, 0) < MIN_SUBS:
        continue
    scored.append((c, w))
scored.sort(key=lambda x: (-x[0], x[1]))
out = scored[:limit]
with open("Resources/words-en.txt", "w", encoding="utf-8") as f:
    f.writelines(f"{w}\t{c}\n" for c, w in out)
print(f"写出 {len(out)} 词，最后一个：{out[-1][1]}（{out[-1][0]}）")
