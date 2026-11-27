"""生成拼音词表 Resources/pinyin-zh.txt。

输入：jieba 的 dict.txt（词 词频 词性，MIT 许可），用 pypinyin（MIT）注音。
输出每行：拼音<TAB>词频<TAB>示例汉字（同一拼音下词频最高的 2 个词，用 / 分隔）。
拼音不带声调和分隔，ü 写作 v；同一拼音的词频相加。

用法：python3 scripts/make-pinyin-lexicon.py <dict.txt> [条数上限]
需要先 pip install pypinyin。
"""
import re
import sys
from collections import defaultdict

from pypinyin import Style, lazy_pinyin

src = sys.argv[1]
limit = int(sys.argv[2]) if len(sys.argv) > 2 else 60000
hanzi = re.compile(r"^[一-鿿]+$")

freq = defaultdict(int)
words = defaultdict(list)
for line in open(src, encoding="utf-8"):
    parts = line.split()
    if len(parts) < 2 or not hanzi.match(parts[0]):
        continue
    word, count = parts[0], int(parts[1])
    py = "".join(lazy_pinyin(word, style=Style.NORMAL, v_to_u=False, errors="ignore"))
    if not re.fullmatch(r"[a-z]+", py):
        continue
    freq[py] += count
    words[py].append((count, word))

ranked = sorted(freq.items(), key=lambda kv: -kv[1])[:limit]
with open("Resources/pinyin-zh.txt", "w", encoding="utf-8") as out:
    for py, count in ranked:
        hint = "/".join(w for _, w in sorted(words[py], reverse=True)[:2])
        out.write(f"{py}\t{count}\t{hint}\n")
print(f"不同拼音 {len(freq)} 个，写出 {len(ranked)} 个")
