# 独立中文数据来源

App 包里的同名 .bin 由这些 .json 转成紧凑格式，内容相同。

- rime.json 来自 [Rime 简体拼音](https://github.com/rime/rime-pinyin-simp) 的拼音与汉字词频。原表来自 Android Open Source Project PinyinIME。做过筛选、同形归并、排序和格式转换。适用 [Apache License 2.0](Apache-2.0)。
- t2ranking.json 从 [THUIR T2Ranking](https://huggingface.co/datasets/THUIR/T2Ranking) 的 queries.train.tsv 提取。对训练问句分词、去重并统计搭配，每个前缀最多保留八项。项目见 [T2Ranking](https://github.com/THUIR/T2Ranking)，附 Apache License 2.0。
- context.json、words.json 是联想用的词语搭配次数和词表，只有计数和词，不含原句。由下面几种语料去重、繁转简、分词后统计，做过筛选和加权：
  - [T2Ranking](https://huggingface.co/datasets/THUIR/T2Ranking) 训练问句，Apache License 2.0。
  - [Tatoeba](https://tatoeba.org) 的中文句子，由 Tatoeba 的贡献者提供，[CC BY 2.0 FR](https://creativecommons.org/licenses/by/2.0/fr/)。
  - SwipeBoard 手写的影视、音乐、体育、游戏搜索句型，项目 MIT 许可。句型里填的部分片名和人名来自 [KdConv](https://github.com/thu-coai/KdConv) 知识库，Apache License 2.0。
  - 分词用 [jieba](https://github.com/fxsjy/jieba)（MIT），繁转简用 [OpenCC](https://github.com/BYVoid/OpenCC)（Apache License 2.0）。
- search.json、extras.json、phrases.json 是 SwipeBoard 实验手写的搜索短语和补充候选，采用项目 MIT 许可。原有拼音词表许可见上级目录 LICENSE.md。

## 仅本地验收版本的可选数据

仅当同目录存在 qbqtc.bin 时，部分中文词语搭配统计来自 QQ 浏览器的 [QQ Browser Query Title Corpus](https://github.com/CLUEbenchmark/QBQTC)，由 CLUE 收录。使用训练集的 query 列，经筛选、去重、分词及频次聚合，每个搭配至少有五条不同查询支持。只保留短前缀、后续词及计数，不附原始记录、网页标题或相关性标注。常见短语可能与原输入文字相同。

原始数据的相关权利归各自权利人所有。项目的代码许可不适用于该数据。尚未确认对外分发授权，普通构建和发行包不包含该表。如有权利、隐私或准确性问题，请通过 [SwipeBoard 项目反馈](https://github.com/SkywingJam/SwipeBoard/issues) 联系我们，我们会及时核实并修正或移除。请不要在公开反馈中粘贴私人输入。
