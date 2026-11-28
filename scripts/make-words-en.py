"""生成英文词表 Resources/words-en.txt。

输入：
- Peter Norvig 的 count_1w.txt（Google Web 语料的词频），词频用它。
- FrequencyWords 的 en_full.txt（OpenSubtitles 字幕词频，CC BY-SA 4.0），用来过滤网页杂词：
  只保留在字幕里出现至少 MIN_SUBS 次的词。
只要纯小写字母的词；单字母只留 a 和 i，两字母词只留 TWO_LETTER 里的（网页语料里大量 lo、nd、rr、de 这类缩写和片段，
会混进连滑结果；2026-11-28 去掉后合成集英文首选 71.3% → 75.0%，FUTO 82.8% → 82.9%）。
三四个字母的词按字幕 / 网页相对词频的比值去掉网页缩写（见 MIN_RATIO），去掉 456 个（dec、ebay、rss、gmt……；KEEP 里的 api、url、pdf 等常打的留下）；
2026-11-28 用旧词表抽的同一批 2971 笔合成轨迹比较，首选 72.97% → 73.17%，用户评测集和 FUTO 不变。按 count_1w 的词频取前 LIMIT 个。
输出每行：词<TAB>次数。

用法：python3 scripts/make-words-en.py <count_1w.txt> <en_full.txt> [LIMIT] [MIN_SUBS] [MIN_RATIO]
"""
import re
import sys

web_path, subs_path = sys.argv[1], sys.argv[2]
limit = int(sys.argv[3]) if len(sys.argv) > 3 else 50000
min_subs = int(sys.argv[4]) if len(sys.argv) > 4 else 3

# 三四个字母的词：字幕里的相对词频不到网页里的 MIN_RATIO 倍就去掉（月份星期缩写、文件格式、网站和技术缩写）。
# 0.002 去得太少，0.01 会误伤 user、info 这类真词。BLOCK 是比值查不出来的剩余杂词。
MIN_RATIO = float(sys.argv[5]) if len(sys.argv) > 5 else 0.005
BLOCK = set("nbsp amp aaa bbb ccc xxx xxxx xyz".split())
# 比值会去掉、但平时真会打的缩写（多是技术词），留下。词表外的词用户打两次也会被个人词库学会。
KEEP = set("api url pdf faq html css sql xml php jpg gif unix perl wiki".split())

TWO_LETTER = set("of to in is on by it or be at as an we us if my do no he up so am me go oh ok hi ah eh uh um "
                 "yo ya ye hm ex ox pm id im tv pc uk mr ms dr vs ad ma pa".split())

subs = {}
for line in open(subs_path, encoding="utf-8", errors="ignore"):
    p = line.split()
    if len(p) == 2 and p[1].isdigit():
        subs[p[0]] = int(p[1])

web = []
for line in open(web_path, encoding="utf-8"):
    w, c = line.rstrip("\n").split("\t")
    web.append((w, int(c)))
web_total = sum(c for _, c in web)
subs_total = sum(subs.values())


def junk_short(w, c):
    """三四个字母的网页杂词。"""
    if len(w) not in (3, 4):
        return False
    if w in KEEP:
        return False
    if w in BLOCK:
        return True
    ratio = (subs.get(w, 0) / subs_total) / (c / web_total)
    return ratio < MIN_RATIO


out = []
removed = []
for w, c in web:
    if not re.fullmatch(r"[a-z]+", w):
        continue
    if len(w) == 1 and w not in ("a", "i"):
        continue
    if len(w) == 2 and w not in TWO_LETTER:
        continue
    if subs.get(w, 0) < min_subs:
        continue
    if junk_short(w, c):
        removed.append(w)
        continue
    out.append((w, c))
    if len(out) >= limit:
        break
with open("Resources/words-en.txt", "w", encoding="utf-8") as f:
    f.writelines(f"{w}\t{c}\n" for w, c in out)
print(f"写出 {len(out)} 词，最后一个：{out[-1][0]}；去掉三四字母杂词 {len(removed)} 个，最常见的：{' '.join(removed[:30])}")
