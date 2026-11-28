"""生成英文二元组词表 Resources/bigrams-en.txt。

输入：scripts/count-text-en.py 数出的词对和一元词频，每个来源一对文件 <前缀>-2w.tsv、<前缀>-1w.tsv，配一个权重：
- Wikipedia 文章导出（CC BY-SA 4.0 / GFDL，https://dumps.wikimedia.org/legal.html ）：量大，覆盖书面词组；
- Tatoeba 英文句子（CC BY 2.0 FR，https://tatoeba.org/en/downloads ）：短句、口语，贴近平时打字。
每个来源只取两个词都在 Resources/words-en.txt 里、次数至少 MIN_COUNT 的词对，
算出 P(词2 | 词1) = 词对次数 / 该来源里词1 的次数，按权重加权平均（某个来源里没有这个词对就按 0 算），
再按混合后的概率乘词1 的次数排序，取前 LIMIT 个。
Tatoeba 的例句约定俗成用 Tom 和 Mary 当主角，这两个名字在里面多得不正常（不去掉时 "and mary" 在全部词对里排第 3，
识别时 and 后面会偏向 mary），所以 Tatoeba 来源里含 tom、mary 的词对都不算（DROP_IN_SOURCE）。

解码器按 P(词2 | 词1) = 文件里的次数 / words-en 里词1 的次数 算条件概率（PathDecoder.setBigrams），
所以写出的次数是 混合概率 × words-en 里词1 的次数（可能带小数）。
输出每行：词1<空格>词2<TAB>次数。

用法：python3 scripts/make-bigrams-en.py <前缀1>:<权重1> [<前缀2>:<权重2> ...] [--limit N] [--min-count N]
例：python3 scripts/make-bigrams-en.py work/wiki:0.5 work/tatoeba:0.5
"""
import sys
from collections import defaultdict

args = sys.argv[1:]
limit, min_count = 300000, 3
if "--limit" in args:
    i = args.index("--limit")
    limit = int(args[i + 1])
    del args[i:i + 2]
if "--min-count" in args:
    i = args.index("--min-count")
    min_count = int(args[i + 1])
    del args[i:i + 2]
sources = [(a.rsplit(":", 1)[0], float(a.rsplit(":", 1)[1])) for a in args]
# 来源文件名里带这个词时，去掉含这些词的词对。
DROP_IN_SOURCE = {"tatoeba": {"tom", "mary"}}
weight_sum = sum(w for _, w in sources)

words = {}
for line in open("Resources/words-en.txt", encoding="utf-8"):
    w, c = line.rstrip("\n").split("\t")
    words[w] = float(c)

prob = defaultdict(float)
for prefix, weight in sources:
    uni = {}
    for line in open(f"{prefix}-1w.tsv", encoding="utf-8"):
        w, c = line.rstrip("\n").split("\t")[:2]
        if w in words:
            uni[w] = int(c)
    n = 0
    for line in open(f"{prefix}-2w.tsv", encoding="utf-8"):
        pair, c = line.rstrip("\n").split("\t")
        c = int(c)
        if c < min_count:
            break  # 输入按次数降序
        a, b = pair.split(" ")
        drop = next((d for k, d in DROP_IN_SOURCE.items() if k in prefix.rsplit("/", 1)[-1]), set())
        if a in drop or b in drop:
            continue
        if a in words and b in words and uni.get(a):
            prob[(a, b)] += weight / weight_sum * c / uni[a]
            n += 1
    print(f"{prefix}：{n} 个词对")

out = sorted(prob.items(), key=lambda kv: (-kv[1] * words[kv[0][0]], kv[0]))[:limit]
with open("Resources/bigrams-en.txt", "w", encoding="utf-8") as f:
    for (a, b), p in out:
        f.write(f"{a} {b}\t{p * words[a]:.6g}\n")
print(f"写出 {len(out)} 个词对")
