# SwipeBoard

macOS 上的屏幕滑动输入键盘，为“Mac 接电视、人坐在沙发上只拿着触控板”的场景设计。

屏幕上浮着一个大号 QWERTY 键盘。用触控板按住拖动（或三指拖移）一笔滑过一个词的字母，键盘就把它识别出来，打进当前的 App。也可以直接点键。英文直接出单词；中文滑出拼音，交给 macOS 自带的拼音输入法转成汉字。

## 功能

- **滑动输入**：一笔一个词，也可以一笔滑多个词（如 `whatis` → `what is`，`wode` → 我的）。英文会参考前一个词判断下一个词。
- **中文**：滑出拼音，由系统“拼音 - 简体”转汉字。系统的汉字候选直接显示在键盘上，带 1–0 编号，点候选或按数字键选字。
- **候选**：每笔给出 3 个候选，点一下替换。退格一次删掉刚滑出的整个词。
- **编辑手势**（参考 Gboard）：
  - 按住空格左右滑：移动光标。
  - 按住退格往左滑：选中要删的词（目标文本框里实时高亮），松手删除；删完可一键撤销。
- **显示和隐藏**：
  - `⌃⌥Space` 或四指轻点触控板：显示/隐藏。
  - 把键盘拖出屏幕左右边缘，或往左右快速一甩：收起成贴边小图标，点图标展开。
  - 前台 App 全屏（如看视频）时自动隐藏，退出全屏恢复。
- **大小和位置**：拖顶部横条移动，拖右上角手柄缩放，菜单里有大小预设。按屏幕比例记住，换到电视也适用。
- **测试平台**：菜单里打开，可以录制滑动样本、做打字测试，记录完整输入过程，用来改进识别。
- **日常记录（可选，默认关）**：菜单里打开后，平时滑动的笔画会脱敏后记在本机，用来改进识别。点击的键、密码框里的输入、罕见词都不记。

## 安装

需要 macOS 13 以上、Xcode 命令行工具（Swift 5.10+）。

```sh
git clone <本仓库>
cd SwipeBoard
scripts/build-app.sh --open
```

打包结果在 `build/SwipeBoard.app`，菜单栏会出现键盘图标。

第一次运行要在“系统设置 → 隐私与安全性 → 辅助功能”里打开 SwipeBoard：键盘靠模拟按键往其他 App 里打字，读系统候选也要用到这个权限。

用中文需要在系统设置里启用“拼音 - 简体”输入法。

签名：脚本优先用登录钥匙串里名为“SwipeBoard Dev”的自签名代码签名证书，这样重新打包后辅助功能授权不会失效；没有这个证书时用临时签名，每次打包后要重新授权。建证书的方法见 [docs/development.md](docs/development.md)。

## 使用速查

| 操作 | 效果 |
|---|---|
| 按住拖动 / 三指拖移经过各字母 | 滑动输入一个或几个词 |
| 点候选栏 | 换成那个候选（中文模式下大字行是系统汉字候选） |
| 数字键 1–0 | 中文输入时选对应编号的系统候选 |
| 🌐 键 | 切换 EN / 中（系统会同时切换输入法） |
| 点退格 | 刚滑出的词整个删掉，否则删一个字 |
| 按住退格往左滑 | 选中要删的词，松手删除；滑回原处取消 |
| 按住空格左右滑 | 移动光标 |
| 拖顶部横条 / 右上角手柄 | 移动 / 缩放键盘 |
| 拖出屏幕左右边缘、往左右快速一甩 | 收起成小图标 |
| `⌃⌥Space`、四指轻点 | 显示 / 隐藏（收起时展开） |

注意：模拟按键只发给最前台的 App。打字前先点一下要输入的文本框。

## 文档

- [docs/plan.md](docs/plan.md)：方向和设计原则
- [docs/status.md](docs/status.md)：现在的功能、测得的效果、待办
- [docs/development.md](docs/development.md)：代码结构、构建签名、测试评测、调试开关、数据来源
- [docs/experiments.md](docs/experiments.md)：识别算法的演进和各项调研的结论
- [docs/voice-input.md](docs/voice-input.md)：语音输入键的可行性（还没做）
- [docs/design/](docs/design/)：界面方案图（浏览器打开）
- [docs/archive/](docs/archive/)：旧版文档

## 数据来源

| 文件 | 来源 | 许可 |
|---|---|---|
| `Resources/words-en.txt`、`bigrams-en.txt` | Peter Norvig 的 Google Web 词频 `count_1w` / `count_2w`，用 FrequencyWords（OpenSubtitles）过滤 | 词频数据见 norvig.com/ngrams；FrequencyWords 内容为 CC BY-SA 4.0 |
| `Resources/pinyin-zh.txt` | FrequencyWords `zh_cn_full`（OpenSubtitles）为主，jieba `dict.txt` 补充，pypinyin 注音，OpenCC 繁转简 | CC BY-SA 4.0；jieba、pypinyin 为 MIT；OpenCC 为 Apache-2.0 |
| 评测用（不进仓库） | FUTO swipe.futo.org 滑动数据集 | MIT |

本仓库是个人项目，没有公开发布。
