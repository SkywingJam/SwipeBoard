"""生成英文词表 Resources/words-en.txt。

输入：
- Peter Norvig 的 count_1w.txt（Google Web 语料的词频），词频用它。
- FrequencyWords 的 en_full.txt（OpenSubtitles 字幕词频，CC BY-SA 4.0），用来过滤网页杂词：
  只保留在字幕里出现至少 MIN_SUBS 次的词。
只要纯小写字母的词；单字母只留 a 和 i，两字母词只留 TWO_LETTER 里的（网页语料里大量 lo、nd、rr、de 这类缩写和片段，
会混进连滑结果；2026-11-28 去掉后合成集英文首选 71.3% → 75.0%，FUTO 82.8% → 82.9%）。按 count_1w 的词频取前 LIMIT 个。
输出每行：词<TAB>次数。

用法：python3 scripts/make-words-en.py <count_1w.txt> <en_full.txt> [LIMIT] [MIN_SUBS]
"""
import re
import sys

web_path, subs_path = sys.argv[1], sys.argv[2]
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 50000
min_subs = int(sys.argv[4]) if len(sys.argv) > 4 else 3

TWO_LETTER = set("of to in is on by it or be at as an we us if my do no he up so am me go oh ok hi ah eh uh um "
                 "yo ya ye hm ex ox pm id im tv pc uk mr ms dr vs ad ma pa".split())

subs = {}
for line in open(subs_path, encoding="utf-8", errors="ignore"):
    p = line.split()
    if len(p) == 2 and p[1].isdigit():
        subs[p[0]] = int(p[1])

out = []
for line in open(web_path, encoding="utf-8"):
    w, c = line.rstrip("\n").split("\t")
    if not re.fullmatch(r"[a-z]+", w):
        continue
    if len(w) == 1 and w not in ("a", "i"):
        continue
    if len(w) == 2 and w not in TWO_LETTER:
        continue
    if subs.get(w, 0) < min_subs:
        continue
    out.append((w, int(c)))
    if len(out) >= limit:
        break
with open("Resources/words-en.txt", "w", encoding="utf-8") as f:
    f.writelines(f"{w}\t{c}\n" for w, c in out)
print(f"写出 {len(out)} 词，最后一个：{out[-1][0]}")
