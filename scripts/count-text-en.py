"""从英文文本数一元词频和二元词对，给 make-words-en.py / make-bigrams-en.py 用。

输入（可混合，按扩展名识别）：
- Wikipedia 文章导出分段 enwiki-YYYYMMDD-pages-articlesN.xml-p…bz2（CC BY-SA 4.0 / GFDL，
  https://dumps.wikimedia.org/enwiki/ ，许可见 https://dumps.wikimedia.org/legal.html ）。
  只取主命名空间（<ns>0</ns>）的非重定向页，粗略去掉模板、表格、引用和链接标记。
- Tatoeba 英文句子 eng_sentences.tsv.bz2（CC BY 2.0 FR，https://tatoeba.org/en/downloads ）：每行“编号<TAB>eng<TAB>句子”。
- 其他 .txt / .txt.bz2：每行一段纯文本。

只数全小写后为纯 a–z 的词。词对只数同一段里紧挨着、中间没有标点、两个词都在 VOCAB 里的；
VOCAB 是 FrequencyWords en_full 里次数最多的 VOCAB_SIZE 个纯字母词（比最终 5 万词表宽，先数后筛）。
每个输入文件用一个进程，数完后去掉这个文件里只出现一次的词对（省内存；make-bigrams-en.py 只用次数 ≥ 3 的词对，
只有在几个文件里各出现一次的词对会因此漏掉，影响很小）。

输出（TSV，按次数降序）：<out>-1w.tsv（词<TAB>次数）、<out>-2w.tsv（词1 词2<TAB>次数）。

用法：python3 -I scripts/count-text-en.py <en_full.txt> <out前缀> <输入文件>...
"""
import bz2
import html
import os
import re
import sys
from collections import Counter
from multiprocessing import Pool

VOCAB_SIZE = 80000
WORD = re.compile(r"[a-z]+")
# 段内切分：标点、数字等任何非字母非空白非撇号的字符都断开词对。
BREAK = re.compile(r"[^A-Za-z'\s]+")

vocab_ids = {}


def load_vocab(path):
    ids = {}
    for line in open(path, encoding="utf-8", errors="ignore"):
        p = line.split()
        if len(p) == 2 and WORD.fullmatch(p[0]):
            ids[p[0]] = len(ids)
            if len(ids) >= VOCAB_SIZE:
                break
    return ids


def count_text(text, uni, bi):
    # 先切再逐词转小写：整段先转小写的话，İ 会变成 i 加组合附点，凭空多出一个 i。
    for seg in BREAK.split(text):
        prev = -1
        for tok in seg.split():
            tok = tok.lower()
            if WORD.fullmatch(tok):
                uni[tok] += 1
                cur = vocab_ids.get(tok, -1)
            else:
                cur = -1  # 带撇号的词（city's、don't）断开
            if prev >= 0 and cur >= 0:
                bi[prev * VOCAB_SIZE + cur] += 1
            prev = cur


# 维基标记清理（粗略，够数词频用）。
REF = re.compile(r"<ref[^>]*/>|<ref[^>]*>.*?</ref>", re.S)
TAG = re.compile(r"<[^>]+>")
TEMPLATE = re.compile(r"\{\{[^{}]*\}\}")
TABLE = re.compile(r"\{\|.*?\|\}", re.S)
FILELINK = re.compile(r"\[\[(?:File|Image|Category):[^\[\]]*(?:\[\[[^\[\]]*\]\][^\[\]]*)*\]\]", re.I)
LINK = re.compile(r"\[\[(?:[^\[\]|]*\|)?([^\[\]]*)\]\]")
EXTLINK = re.compile(r"\[https?://\S+\s*([^\]]*)\]")
URL = re.compile(r"https?://\S+")
HEADING = re.compile(r"^=+.*?=+\s*$", re.M)


def clean_wiki(t):
    t = html.unescape(t)
    t = re.sub(r"<!--.*?-->", " ", t, flags=re.S)
    t = REF.sub(" ", t)
    for _ in range(4):
        t2 = TEMPLATE.sub(" ", t)
        if t2 == t:
            break
        t = t2
    t = TABLE.sub(" ", t)
    t = FILELINK.sub(" ", t)
    t = LINK.sub(r"\1", t)
    t = EXTLINK.sub(r"\1", t)
    t = URL.sub(" ", t)
    t = TAG.sub(" ", t)
    t = HEADING.sub(" ", t)
    t = t.replace("'''", "").replace("''", "")
    # 模板残留行（| 参数、{{ 开头、}} 结尾）整行去掉。
    return "\n".join(l for l in t.split("\n") if not l.lstrip().startswith(("|", "{", "}", "!")))


def count_file(path):
    uni, bi = Counter(), Counter()
    opener = bz2.open if path.endswith(".bz2") else open
    name = os.path.basename(path)
    with opener(path, "rt", encoding="utf-8", errors="ignore") as f:
        if ".xml" in name:
            ns, buf = None, None
            for line in f:
                if buf is None:
                    s = line.strip()
                    if s.startswith("<ns>"):
                        ns = s[4:-5]
                        continue
                    if not s.startswith("<text") or s.endswith("/>"):
                        continue
                    line = line.split(">", 1)[1] if ">" in line else ""
                    buf = []
                if "</text>" in line:
                    buf.append(line.split("</text>")[0])
                    body = "".join(buf)
                    buf = None
                    if ns == "0" and not body.lstrip().upper().startswith("#REDIRECT"):
                        count_text(clean_wiki(body), uni, bi)
                else:
                    buf.append(line)
        elif name.startswith("eng_sentences"):
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) == 3:
                    count_text(p[2], uni, bi)
        else:
            for line in f:
                count_text(line, uni, bi)
    bi = Counter({k: c for k, c in bi.items() if c > 1})
    print(f"{name}：{sum(uni.values())} 词，{len(bi)} 个词对（次数 > 1）", flush=True)
    return uni, bi


def init(vocab_path):
    global vocab_ids
    vocab_ids = load_vocab(vocab_path)


if __name__ == "__main__":
    vocab_path, out, inputs = sys.argv[1], sys.argv[2], sys.argv[3:]
    init(vocab_path)
    words = sorted(vocab_ids, key=vocab_ids.get)
    uni, bi = Counter(), Counter()
    with Pool(min(4, len(inputs)), initializer=init, initargs=(vocab_path,)) as pool:
        for u, b in pool.imap_unordered(count_file, inputs):
            uni.update(u)
            bi.update(b)
            del u, b
    with open(f"{out}-1w.tsv", "w", encoding="utf-8") as f:
        f.writelines(f"{w}\t{c}\n" for w, c in sorted(uni.items(), key=lambda kv: (-kv[1], kv[0])))
    with open(f"{out}-2w.tsv", "w", encoding="utf-8") as f:
        for k, c in sorted(bi.items(), key=lambda kv: (-kv[1], kv[0])):
            f.write(f"{words[k // VOCAB_SIZE]} {words[k % VOCAB_SIZE]}\t{c}\n")
    print(f"合计 {sum(uni.values())} 词、{len(uni)} 种；{len(bi)} 个词对")
