"""把 wordfreq 的 large_en.msgpack.gz 转成“词<TAB>每十亿词出现次数”的 TSV，给 make-words-en.py 用。

wordfreq（Robyn Speer，数据 CC BY-SA 4.0）综合了维基、字幕（OpenSubtitles、SUBTLEX）、新闻、
Google Books Ngrams、网页（OSCAR）、Twitter、Reddit 的英文词频：
  https://raw.githubusercontent.com/rspeer/wordfreq/master/wordfreq/data/large_en.msgpack.gz
许可见 https://github.com/rspeer/wordfreq#license 。
文件格式（cBpack）：msgpack 数组，第一项是格式说明，第 i+1 项是词频为 10^(-i/100) 的词的列表。
这里自带一个最小的 msgpack 读取器，不用装第三方包。

用法：python3 scripts/wordfreq-to-tsv.py <large_en.msgpack.gz> <输出.tsv>
"""
import gzip
import struct
import sys


def unpack(b, i=0):
    t = b[i]
    if t <= 0x7F:
        return t, i + 1
    if 0x80 <= t <= 0x8F:
        return read_map(b, i + 1, t & 0x0F)
    if 0x90 <= t <= 0x9F:
        return read_array(b, i + 1, t & 0x0F)
    if 0xA0 <= t <= 0xBF:
        n = t & 0x1F
        return b[i + 1:i + 1 + n].decode("utf-8"), i + 1 + n
    if t == 0xC0:
        return None, i + 1
    if t in (0xC2, 0xC3):
        return t == 0xC3, i + 1
    if t >= 0xE0:
        return t - 0x100, i + 1
    fixed = {0xCC: ">B", 0xCD: ">H", 0xCE: ">I", 0xCF: ">Q", 0xD0: ">b", 0xD1: ">h", 0xD2: ">i", 0xD3: ">q",
             0xCA: ">f", 0xCB: ">d"}
    if t in fixed:
        fmt = fixed[t]
        n = struct.calcsize(fmt)
        return struct.unpack(fmt, b[i + 1:i + 1 + n])[0], i + 1 + n
    lens = {0xD9: ">B", 0xDA: ">H", 0xDB: ">I", 0xC4: ">B", 0xC5: ">H", 0xC6: ">I",
            0xDC: ">H", 0xDD: ">I", 0xDE: ">H", 0xDF: ">I"}
    fmt = lens[t]
    k = struct.calcsize(fmt)
    n = struct.unpack(fmt, b[i + 1:i + 1 + k])[0]
    j = i + 1 + k
    if t in (0xD9, 0xDA, 0xDB):
        return b[j:j + n].decode("utf-8"), j + n
    if t in (0xC4, 0xC5, 0xC6):
        return b[j:j + n], j + n
    if t in (0xDC, 0xDD):
        return read_array(b, j, n)
    return read_map(b, j, n)


def read_array(b, i, n):
    out = []
    for _ in range(n):
        v, i = unpack(b, i)
        out.append(v)
    return out, i


def read_map(b, i, n):
    out = {}
    for _ in range(n):
        k, i = unpack(b, i)
        v, i = unpack(b, i)
        out[k] = v
    return out, i


data, _ = unpack(gzip.open(sys.argv[1]).read())
header, buckets = data[0], data[1:]
assert header.get("format") == "cB", header
with open(sys.argv[2], "w", encoding="utf-8") as f:
    for i, words in enumerate(buckets):
        per_billion = 10 ** (-i / 100) * 1e9
        for w in words:
            f.write(f"{w}\t{per_billion:.0f}\n")
print(f"{sum(len(w) for w in buckets)} 个词")
