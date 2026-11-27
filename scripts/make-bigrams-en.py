"""生成英文二元组词表 Resources/bigrams-en.txt。

输入：Peter Norvig 的 count_2w.txt（Google Web 语料的词对计数，每行“词1 词2<TAB>次数”），
与 words-en.txt 的词频来自同一份语料，可以直接算条件概率 P(词2 | 词1) = 次数(词1 词2) / 次数(词1)。
大小写合并成小写；只保留两个词都在 Resources/words-en.txt 里的词对。
输出每行：词1<空格>词2<TAB>次数。

用法：python3 scripts/make-bigrams-en.py <count_2w.txt>
"""
import re
import sys
from collections import defaultdict

vocab = {line.split("\t")[0] for line in open("Resources/words-en.txt", encoding="utf-8")}
counts = defaultdict(int)
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    try:
        pair, c = line.rstrip("\n").split("\t")
        a, b = pair.lower().split(" ")
    except ValueError:
        continue
    if a in vocab and b in vocab and re.fullmatch(r"[a-z]+", a + b):
        counts[(a, b)] += int(c)
with open("Resources/bigrams-en.txt", "w", encoding="utf-8") as out:
    for (a, b), c in sorted(counts.items(), key=lambda kv: -kv[1]):
        out.write(f"{a} {b}\t{c}\n")
print(f"写出 {len(counts)} 个词对")
