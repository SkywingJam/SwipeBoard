"""生成拼音词表 Resources/pinyin-zh.txt。

输入：
- 字幕词频（主）：FrequencyWords 的 zh_cn_full.txt（OpenSubtitles，每行“词 次数”，CC BY-SA 4.0）。
  口语和影视用词的频率比新闻语料准，比如“谢谢”“你好”“综艺”。
- jieba 的 dict.txt（补充，每行“词 词频 词性”，MIT）：补上字幕里没有的词，权重较低。
用 pypinyin（MIT）注音；字幕里混有繁体，用 OpenCC（opencc-python-reimplemented，Apache-2.0）转成简体后合并。

两份词频各自换算成“每百万次”，合并分数 = 字幕 + JIEBA_WEIGHT × jieba。
输出每行：拼音<TAB>分数<TAB>示例汉字（同一拼音下分数最高的 2 个词，用 / 分隔）。
拼音不带声调和分隔，ü 写作 v；同一拼音的分数相加。

用法：python3 scripts/make-pinyin-lexicon.py <zh_cn_full.txt> <jieba dict.txt> [条数上限]
需要先 pip install pypinyin opencc-python-reimplemented。
"""
import re
import sys
from collections import defaultdict

from opencc import OpenCC
from pypinyin import Style, lazy_pinyin

t2s = OpenCC("t2s")

JIEBA_WEIGHT = 0.3
subs_path, jieba_path = sys.argv[1], sys.argv[2]
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 60000
hanzi = re.compile(r"^[一-鿿]+$")


def read(path):
    counts = {}
    for line in open(path, encoding="utf-8"):
        parts = line.split()
        if len(parts) >= 2 and hanzi.match(parts[0]) and parts[1].isdigit():
            w = t2s.convert(parts[0])
            counts[w] = counts.get(w, 0) + int(parts[1])
    total = sum(counts.values())
    return {w: c * 1e6 / total for w, c in counts.items()}


subs = read(subs_path)
jieba = read(jieba_path)
score = defaultdict(float)
for w, v in subs.items():
    score[w] += v
for w, v in jieba.items():
    score[w] += JIEBA_WEIGHT * v

freq = defaultdict(float)
words = defaultdict(list)
for word, s in score.items():
    py = "".join(lazy_pinyin(word, style=Style.NORMAL, v_to_u=False, errors="ignore"))
    if not re.fullmatch(r"[a-z]+", py):
        continue
    freq[py] += s
    words[py].append((s, word))

ranked = sorted(freq.items(), key=lambda kv: -kv[1])[:limit]
with open("Resources/pinyin-zh.txt", "w", encoding="utf-8") as out:
    for py, s in ranked:
        hint = "/".join(w for _, w in sorted(words[py], reverse=True)[:2])
        out.write(f"{py}\t{s:.3f}\t{hint}\n")
print(f"字幕 {len(subs)} 词，jieba {len(jieba)} 词，不同拼音 {len(freq)} 个，写出 {len(ranked)} 个")
