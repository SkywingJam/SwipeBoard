<p align="center"><img src="docs/images/icon.png" width="112" alt="SwipeBoard 图标"></p>

<h1 align="center">SwipeBoard</h1>

[English](README.md) · **简体中文**

<p align="center">
  <img src="docs/images/banner-zh.png" width="820" alt="SwipeBoard：Mac 接电视，坐在沙发上滑动打字">
</p>

**macOS 上的滑动输入键盘：Mac 接电视，坐在沙发上用触控板或鼠标打字。**

屏幕上浮着一个大键盘。一笔滑过一个词的字母（用鼠标或触控板按住拖动，或三指拖移），SwipeBoard 就把它打进最前面的 App。也可以直接点键。英文直接出单词；中文滑出拼音，交给 macOS 自带的拼音输入法转成汉字。

## 亮点

**打字**
- 一笔一个词，也可以一笔滑几个词（`whatis` → `what is`，`wode` → 我的）。
- 每笔给 3 个候选，点一下替换；退格一次删掉刚滑出的整个词。
- 英文点空格或逗号后，候选栏推荐下一个词，点一下就接着打。
- 英文会参考前一个词猜下一个词。在公开的 FUTO 滑动数据集（3000 笔）上，首选正确率 86.9%。
- 会学你常用的词，英文也能学会词表里没有的词，比如人名（可关）。

**中文**
- 滑出拼音，系统拼音的候选直接显示在键盘上，带 1–0 编号，点候选或按数字键选字，点空格选第一项。想在空格键上看清首选词，可以打开设置 → 大屏模式 → 远看提示 → 在空格键上显示拼音首选词。
- 点右侧箭头展开全部候选，再点一次收起。用 SwipeBoard 点选或按屏幕空格选完拼音后，可以连续点联想词，空位会补上标点。
- 记住你常打的中文句子，再打开头时把剩下的部分放进联想。可以在菜单栏的“常打的句子”里关掉，或忘掉某一句。
- 默认用系统拼音。设置里打开“独立中文”可用本地词典直接选字，支持滑 `wancheng` 后点 `l` 选“完成了”。

**编辑**
- 按住空格左右滑：移动光标。
- 按住退格往左滑：选中要删的词，目标文本框里实时高亮，松手删除。候选栏左端有撤销按钮，撤销后变成重做。
- 麦克风按钮：用 macOS 听写、[Handy](https://handy.computer) 或 [Wispr Flow](https://wisprflow.ai) 语音输入。

**为电视做的**
- 大屏模式：光标所在的键浮起，滑动时气泡显示实时首选，点键时弹出放大的字母，字号可调大，还有高对比风格。
- 识别在后台进行，滑动一直流畅（100 Hz 实测几乎不掉帧）。

**不碍事**
- `⌃⌥Space`、四指轻点、菜单栏图标都能显示 / 隐藏；左上角的 − 按钮也能隐藏。
- 往左右一甩，或拖出屏幕边缘，收起成贴边小图标。
- 前台 App 全屏时自动隐藏。
- 可选“跟着输入框”：点进文本框时键盘弹到它旁边，不盖住它；离开输入框后自动隐藏。

## 截图

| | |
|:---:|:---:|
| <img src="docs/images/keyboard-light.png" width="400" alt="浅色外观"> | <img src="docs/images/keyboard-chinese.png" width="400" alt="中文和系统候选"> |
| 跟随系统外观，浅色时是浅色键盘 | 中文：系统候选显示在键盘上 |
| <img src="docs/images/keyboard-high-contrast.png" width="400" alt="大屏模式的高对比风格"> | <img src="docs/images/follow-text-field.png" width="400" alt="键盘放在输入框下方"> |
| 大屏模式、高对比，光标所在的键浮起 | “跟着输入框”：放在输入框正下方 |

## 安装

需要 macOS 13 以上。

### 下载

Apple 芯片 Mac 的预发布版在 [Releases](https://github.com/SkywingJam/SwipeBoard/releases) 页面。

1. 下载 `SwipeBoard-<版本>-arm64.zip`，解压后把 `SwipeBoard.app` 拖进“应用程序”。
2. 打开它。因为没有经过 Apple 公证，第一次打开会被拦下：去“系统设置 → 隐私与安全性”，往下找到并点“仍要打开”。
3. 设置窗口提示时，在“系统设置 → 隐私与安全性 → 辅助功能”里打开 SwipeBoard。

之后的版本用同一张证书签名，更新后不用重新授权。

### 从源码构建

需要 Xcode 命令行工具（Swift 5.10+）。

```sh
git clone https://github.com/SkywingJam/SwipeBoard.git
cd SwipeBoard
scripts/build-app.sh --open
```

打包结果在 `build/SwipeBoard.app`，菜单栏会出现键盘图标。

- **辅助功能权限**：第一次运行时，设置窗口会提示在“系统设置 → 隐私与安全性 → 辅助功能”里打开 SwipeBoard。键盘靠模拟按键往其他 App 里打字，读系统拼音候选也要用到这个权限。
- **中文**：在系统设置里启用“拼音 - 简体”输入法。
- **签名**：打包脚本优先用登录钥匙串里名为“SwipeBoard Dev”的自签名代码签名证书，这样重新打包后授权不会失效；没有这个证书时用临时签名，每次打包后要重新授权。建证书的方法见 [docs/development.md](docs/development.md)。

## 使用速查

| 操作 | 效果 |
|---|---|
| 按住拖动（或三指拖移）经过各字母 | 滑动输入一个或几个词 |
| 点候选 | 换成那个候选 |
| 数字键 1–0（中文） | 选对应编号的系统候选 |
| 有拼音候选时点空格 | 选中第一项 |
| 🌐 键 | 切换 EN / 中（系统输入法同时切换） |
| 点退格 | 刚滑出的词整个删掉，否则删一个字 |
| 按住退格往左滑 | 选中要删的词，松手删除；滑回原处取消 |
| 候选栏左端 ↩︎ / ↪︎ | 撤销 / 重做刚才的删除 |
| 候选栏右端 🎤 | 开始 / 停止听写 |
| 按住空格左右滑 | 移动光标 |
| 拖顶部横条 / 右上角手柄 | 移动 / 缩放 |
| 左上角 − | 隐藏 |
| 往左右一甩，或拖出屏幕左右边缘 | 收起成贴边小图标 |
| `⌃⌥Space`、四指轻点 | 显示 / 隐藏 |

模拟按键只发给最前面的 App，打字前先点一下要输入的文本框（或打开“跟着输入框”）。

大小预设（屏幕宽度 25%–80%）、大屏模式和其他选项在菜单栏图标和设置窗口里。界面是中文或英文，跟随系统语言。

## 隐私

所有数据都只在本机。SwipeBoard 自己不录音，麦克风按钮只负责启动你选的听写工具。

- **学到的词和中文句子**存在本机，可以在设置里清除。句子打过两次才写进文件。密码框里不学。
- **日常记录**默认关。打开后会记下滑动轨迹和推断的答案，用来改进识别；不记点击的键、密码框里的输入、罕见词（如人名）、App、前后文字和时间。

## 文档

- [docs/plan.md](docs/plan.md)：方向和设计原则
- [docs/status.md](docs/status.md)：现在的功能、测得的效果、待办
- [docs/development.md](docs/development.md)：代码结构、构建签名、测试评测、调试开关
- [docs/experiments.md](docs/experiments.md)：识别算法的演进和各项调研的结论
- [docs/voice-input.md](docs/voice-input.md)：语音输入的调研和已做的部分
- [docs/design/](docs/design/)：界面方案图（浏览器打开）

## 数据来源

| 文件 | 来源 | 许可 |
|---|---|---|
| `Resources/words-en.txt` | Robyn Speer 的 [wordfreq](https://github.com/rspeer/wordfreq) 词频（`large_en`，综合 Wikipedia、OpenSubtitles 和 SUBTLEX 字幕、NewsCrawl 新闻、Google Books Ngrams、OSCAR 网页、Twitter、Reddit），用 [FrequencyWords](https://github.com/hermitdave/FrequencyWords) `en_full`（OpenSubtitles 2018）过滤。SUBTLEX 数据归功于其作者（Brysbaert、New 等），可免费使用 | wordfreq 数据为 CC BY-SA 4.0；FrequencyWords 内容为 CC BY-SA 4.0 |
| `Resources/bigrams-en.txt` | 从英文 [Wikipedia](https://dumps.wikimedia.org/enwiki/) 文章导出（2026-11-01 版前 4 段）和 [Tatoeba](https://tatoeba.org/en/downloads) 英文句子自行统计的词对次数 | Wikipedia 文本为 CC BY-SA 4.0 / GFDL；Tatoeba 为 CC BY 2.0 FR |
| `Resources/pinyin-zh.txt` | FrequencyWords `zh_cn_full`（OpenSubtitles）为主，jieba `dict.txt` 补充，pypinyin 注音，OpenCC 繁转简 | CC BY-SA 4.0；jieba、pypinyin 为 MIT；OpenCC 为 Apache-2.0 |
| `Resources/Chinese/` | 可选的独立中文用 Rime 简体拼音，两种中文模式的联想用 T2Ranking、Tatoeba 和手写短语 | [各文件的来源和许可](Resources/Chinese/NOTICE.md) |
| 评测用（不进仓库） | FUTO swipe.futo.org 滑动数据集 | MIT |

## 许可证

源代码使用 [MIT 许可证](LICENSE)。`Resources/` 里的三份 `.txt` 词表由上面的数据整理而来，按 CC BY-SA 4.0 发布，见 [Resources/LICENSE.md](Resources/LICENSE.md)。App 包里放的是打包时由它们生成的紧凑格式（`.bin`，数据和许可都一样）。
