# 开发说明

## 代码结构

| 目录 | 内容 |
|---|---|
| `Sources/SwipeCore` | 不依赖界面的部分：键盘几何（`KeyboardLayout`）、识别（`PathDecoder` 新解码器，`SwipeRecognizer` 旧的简化 SHARK2，只留着对比）、输入逻辑（`InputController`）、词表读取和合成轨迹（`Lexicon`）、个人词库（`UserLexicon`） |
| `Sources/SwipeBoard` | 菜单栏 App：键盘面板和绘制（`KeyboardView`，滑动轨迹 `TrailView`）、模拟按键 / 快捷键 / 输入法切换 / 面板位置（`System`）、读系统候选（`SystemCandidates`）、测试平台（`TestBench`）、贴边小图标（`DockIcon`）、四指轻点（`TrackpadGestures`）、全屏检测（`FullscreenWatcher`）、调试探针（`IMEProbe`） |
| `Sources/swipecheck` | 命令行检查和评测工具 |
| `Resources` | 英文词表、英文二元组、拼音词表 |
| `scripts` | 打包脚本、词表生成脚本、FUTO 数据转换脚本 |

键盘坐标：键宽 = 1，字母区左上角为原点，y 向下。字母区和底行占 y 0–4，数字行在 y −0.8–0（放在负坐标上，加数字行之前录的轨迹不用换算）。识别器和界面用同一份坐标。

## 构建和签名

```sh
swift build -c release            # 编译全部
scripts/build-app.sh --open       # 打包成 build/SwipeBoard.app 并启动
```

- 只有 Xcode 命令行工具，没有 Xcode，所以用 SwiftPM 编译，再由脚本拼出 .app。
- 签名：脚本优先用登录钥匙串里的自签名证书“SwipeBoard Dev”。签名身份绑定证书，重新打包后辅助功能授权保留；没有证书时退回临时签名，每次打包都要重新授权。
- 建证书（换电脑时）：用 `/usr/bin/openssl` 生成带 `extendedKeyUsage=codeSigning`、`keyUsage=digitalSignature` 的自签名证书，导出 p12，再 `security import id.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign`。不用设为受信任，codesign 照样能用。用系统自带的 `/usr/bin/openssl`（LibreSSL）导出的 p12 能直接导入（实测）；换用 Homebrew 的 OpenSSL 3 以上时可能要加 `-legacy`（没试过）。
- 每次打包的 `CFBundleVersion` 带时间戳。
- 词表和二元组：仓库里的 `Resources/*.txt` 是源头（生成脚本、评测、门禁都读它们）。`build-app.sh` 用 `swipecheck --pack 输入.txt 输出.bin` 把解码器要用的数组（前缀树、代价、文字、二元组、后继）算好写成文件，App 启动时只读映射，不解包也不建树：加载约 3.5 ms，映射的页不算内存占用，系统紧张时直接丢掉，识别前再一次读回。代价是三份文件共 12.2 MB（文本 8.3 MB）。打包时把映射回来的内容和文本逐条比对，不一致就失败；App 包里不放 `.txt`。格式见 `Sources/SwipeCore/FlatImage.swift`，加载时核对 CRC-32 和各数组的下标范围。`bigrams-en.bin` 里存的是词的编号，只认同一次打包的 `words-en.bin`。读文本时在内存里现建同样的字节，后面走同一条路径；`perf-check` 的 `packed_mismatch` 再比两种来源的识别结果。改了解码器的数组布局，要把 `FlatImage` 的版本号加 1。
- 加载时先读 App 包里的 `.bin`。缺失或读取失败时依次尝试包内和源码仓库的 `.txt`。英文词表全部读不到时，启动提示区分缺失和损坏。拼音词表或英文二元组读取失败时会记录原因，英文输入仍可用。
- 独立中文和联想的表也转成紧凑格式：源头是 `Resources/Chinese/*.json`，`--pack` 转成同名 `.bin` 并逐条比对，App 包里不放 `.json`。`rime`、`t2ranking`、`qbqtc`、`context`、`words` 直接映射文件，查到哪行读哪行，简拼补全在打包时算好。从源码运行时读 `.json`，在内存里转成同样的格式。格式见 `Sources/SwipeCore/ChineseTable.swift`。缺表或损坏时只停用用到它的功能：`rime`、`extras`、`search` 影响独立中文，`phrases`、`t2ranking` 影响独立中文和联想，`qbqtc` 当作没有，`context`、`words` 任一缺了就退回旧的联想排序。
- 联想排序在 `Sources/SwipeCore/ChineseRanking.swift`，只查 `phrases`、`context`、`words`。`t2ranking` 和 `qbqtc` 只给退回时的旧排序用，正常情况下不影响联想。
- 记住常打的句子在 `Sources/SwipeCore/ChineseMemory.swift`，打过两次以上的写进 `~/Library/Application Support/SwipeBoard/learning/zh-phrases.json`。关掉“自动学习用词”时不记也不提示，菜单栏的“常打的句子”可以单独关、逐句忘掉。
- 二进制在签名前 `strip -x`（去掉本地符号，1.9 MB → 1.1 MB）。

## 独立中文验收

先退出正在运行的 SwipeBoard，再打开 `build/zh-acceptance/SwipeBoard.app`。验收包和日用版使用相同的应用标识、设置和快捷键。用完退出验收包，重新打开应用程序里的版本即可。

1. 默认用系统拼音。滑 `zhoumo`，在 SwipeBoard 点“周末”或点屏幕空格选首项，接着点“综艺”“推荐”。点按 `zhoumozongyi` 后先只选“周末”，应保留剩余的系统候选，等选完“综艺”再显示联想。只根据成功点选的系统候选标题联想，数字键、实体键盘或输入法自己的候选窗都不猜选了哪个字。
2. 打开“独立中文”。滑 `wancheng` 后先别选，点 `l` 应首选“完成了”。点退格应恢复“完成”。也试 `zhidao` 加 `l`、`jintian` 加 `tq`、`keyi` 加 `m`。简拼补全用于点按的末尾，不改变滑动识别器。
3. 独立中文每页最多八项，收起时一行，可点选或按屏幕数字 1–8。点右侧箭头，整个键盘换成选字面板。用 `shi` 试第八项以外的同音字，退格应回到选中项所在页。滑 `shipin` 分别选“视频”“食品”“饰品”，退格改选后看联想是否跟着变。两个模式都可以连点联想，也可以直接续滑。
4. 试 `kuaidi` → 快递 → 查询。关闭“独立中文”应恢复系统拼音。同一句话（如“周末综艺推荐”）打两遍并按回车，第三次选完“周末”应首推“综艺推荐”，点一下补完整句，退格整段撤回。菜单栏“常打的句子”里能看到它，点一下就忘掉。
5. 系统拼音和独立中文在确认后共用一行，先排最多八个词，再用「，。？！、……」补空位。试“墨尔本”，点同一行的问号，应该直接得到“墨尔本？”。展开后可点全部六个标点和最多 24 个联想。没有候选时，右侧恢复麦克风。系统选字时展开只显示输入法实际提供的选项。选项较多时用面板顶上的左右箭头翻页。点右上角收起保留拼音，点一个候选则正常选字，恢复键盘。
6. 用系统拼音逐键点 `zhoumo`，再点“周末”。按键之间和等联想时，主行应直接换词，不能短暂变空、显示麦克风或把次行拼音移上来。再试空格选字、联想接滑和展开选字。等待期间点旧词应无效，换输入框应立即撤下旧词。

离屏检查可用 `SNAP_ZH_CONTEXT=墨尔本 build/zh-acceptance/SwipeBoard.app/Contents/MacOS/SwipeBoard --snapshot /tmp/swipeboard-zh.png zhoumo --zh`。加 `SNAP_ZH_MORE=1` 先点展开。改用 `SNAP_ZH_DIRECT=1` 和 `shi --zh` 可看独立中文，`nihao --zh --fake-system` 可看模拟的系统候选。输入框和已确认的文字由测试提供，联想用包内实际词表。

`SWIPEBOARD_VERSION=0.2.10-local.zh6 scripts/build-app.sh --local-qq` 从 Git 忽略的 `local-data/qbqtc.json` 读取单独保存的聚合词表，转成 `Chinese/qbqtc.bin` 放进上面的本地验收包。缺表时会停下。普通构建和发布脚本均不读取这份表。要去掉 QQ，用普通构建重新打包，不要手改已签名的 App。数据来源和反馈渠道见 [NOTICE.md](../Resources/Chinese/NOTICE.md)。

独立中文按需加载。识别仍走拼音解码器，最多合选八笔，联想用本次输入中最近确认的汉字。候选排好前不写入目标应用。可对两种包分别跑 `Contents/MacOS/SwipeBoard --check-logic`，用离屏键盘和假输入框检查。

## 发布

- `scripts/package-release.sh 0.1.0`：按这个版本号打包（`SWIPEBOARD_VERSION` 写进 Info.plist），用“SwipeBoard Dev”证书签名，生成 `dist/SwipeBoard-0.1.0-arm64.zip` 和 `.sha256`（`dist/` 不进仓库）。没有这张证书时脚本直接退出：发布包换了签名，用户更新后要重新授权辅助功能。
- 没有 Apple 开发者账号，没做公证：别人第一次打开要在“系统设置 → 隐私与安全性”里点“仍要打开”（macOS 15 起右键打开不再管用），README 的“下载”一节写了步骤。
- 现在只打 Apple 芯片（arm64）。Intel 版要 `swift build --arch arm64 --arch x86_64`，没有 Intel 机器测试，先不发。
- 发版：先跑 `perf-check`，再用 `gh release create v版本 dist/*.zip dist/*.sha256 --prerelease` 上传。
- 更新本机和 Mini 上装着的 App（v0.2.4、v0.2.5 都这样装）：先把 `/Applications/SwipeBoard.app` 打包备份到 `~/Library/Application Support/SwipeBoard/Backups/` 并解开核对；新包核对签名的 designated requirement 和旧版相同；用 JXA 的 `NSRunningApplication.terminate` 正常退出旧版（让它把词库写盘）；换掉 App；再用一次性 launchd 任务启动：plist 只有 `Label`、`ProgramArguments = ["/usr/bin/open", "-g", "/Applications/SwipeBoard.app"]`、`RunAtLoad`，`launchctl bootstrap gui/$(id -u)` 后等 `last exit code = 0`，再 `launchctl bootout`。最后核对：父进程是 1，`launchctl print gui/$(id -u)/application.com.skywingjam.swipeboard.*` 里没有 `CLAUDE` / `T3CODE_` / `CODEX_` 开头的环境变量（`ps eww` 在本机看不到环境变量，不能用来查），可执行文件的 SHA-256 和发布包一致。原因：代理会话直接启动的 App 会在 T3 关闭会话时被杀掉（pingdotgg/t3code#41178）；2026-12-12 Mini 上这样启动的 0.2.4 在会话结束后连续跑了 5 个半小时。
- 打包标识 `com.skywingjam.swipeboard`（v0.2.0 起；之前是开发时的 `local.swipeboard`）。改标识会让辅助功能授权失效（要重新授权一次）；设置（UserDefaults 按标识存）由 `SettingsMigration` 在启动时从旧标识搬过来。以后不要再改。

## App 图标

`scripts/make-icon.sh` 生成 `Resources/AppIcon.icns`（16–1024 各尺寸）和 README 用的 `docs/images/icon.png`，画法在 `scripts/make-icon.swift`：浅色底、白色键帽（S）、一道蓝色滑动轨迹从键帽后面斜着穿过（2026-11-28 用户从四个方向里选定）。`build-app.sh` 把图标放进 App（`CFBundleIconFile`）。改了画法重跑脚本，图标文件和画法一起提交。

## 更新配图

`scripts/update-images.sh` 一键重新生成 `docs/images/` 的全部配图：横幅（中英）、浅色、中文、高对比几张离屏画，不需要屏幕和权限。加 `--with-screen` 再截一张“跟着输入框”的真实屏幕：会用 Brave 或 Chrome 打开一个演示页、临时启动键盘（`-followFocus YES` 只对这次运行生效），按 `SWIPEBOARD_FOCUSLOG` 记下的输入框和键盘位置算截图范围，只截这一块；要屏幕亮着、终端有屏幕录制权限。界面改了样子之后跑一遍再提交。

## 检查和评测（swipecheck）

```sh
swift build -c release
.build/release/swipecheck                       # 输入逻辑检查（60 项）+ 旧识别器在合成轨迹上的准确率
.build/release/swipecheck --decoder             # 新解码器在合成轨迹上的评测（英文）
.build/release/swipecheck --decoder --lexicon pinyin-zh   # 拼音
.build/release/swipecheck --replay              # 用测试平台的真实记录评测新旧识别器
.build/release/swipecheck --report out.html     # 同上，另外生成 HTML 报告（在键盘图上画出每一笔）
```

常用选项：

| 选项 | 作用 |
|---|---|
| `--decoder --sloppy` | 合成轨迹加上冲过头、起笔小钩和手抖 |
| `--decoder --tune` | 只用合成轨迹调参（坐标下降） |
| `--replay --tune [路径…]` | 用真实记录 + 合成轨迹调参；路径里文件名带 `futo` 的算作 FUTO 数据 |
| `--replay --context` | 用记录里的上一个词作为上下文（FUTO 数据有） |
| `--no-bigrams` | 关掉英文二元组，做对比 |
| `--all-misses` | 列出所有认错的笔（默认只看前 200 笔） |

`--replay` 不给路径时读 `~/Library/Application Support/SwipeBoard/sessions/`，不含子文件夹。

## 评测数据（仓库外）

真实轨迹不进代码仓库（仓库以后公开），放在私有仓库 [SkywingJam/SwipeBoard-data](https://github.com/SkywingJam/SwipeBoard-data)，本机克隆在 `~/Working Bench/SwipeBoard-data`；放在别处时设环境变量 `SWIPEBOARD_EVAL_DIR`。内容和加新记录的步骤见那个仓库的 README。

- `user/train`、`futo/futo-dev-1000.jsonl`：调参用。`user/test`、`futo/futo-test-3000.jsonl`：只用来评分（门禁里的真实数据指标），不要拿来调参。
- 调参：`.build/release/swipecheck --replay --tune "$D/user/train" "$D/futo/futo-dev-1000.jsonl"`（`D` 是评测数据文件夹）。
- 爬坡实验：`.build/release/swipecheck --climb [--context] [--set 名=值]... [--synthetic] [--dump 文件] <文件或目录>...`。4 线程并行回放、不跑旧识别器，FUTO 1 万笔约 12 秒。`--set` 改解码器参数（名字见 `PathDecoder.Params.set`，前缀 `en.` / `zh.` 只改一种语言，`backoff` 改二元组回退值）；`--synthetic` 加上门禁的中英文合成集；`--dump` 把每笔前 10 个候选连同语言模型那部分代价（`lm`，轨迹代价 = −score − lm）写成 JSON Lines，给误差分析用。`swipecheck --perf` 认环境变量 `SWIPECHECK_SET="名=值,en.名=值"`，看参数对合成集和耗时的影响。
- 评分：`.build/release/swipecheck --replay "$D/user/test"`；FUTO 加 `--context`。`--json 文件` 把首选、前 3 准确率写成 JSON（这时不跑旧识别器）。
- 新录的采样记录用 `python3 scripts/split-sessions.py` 分进 train / test（按笔画哈希固定划分），评测集变了要同时更新 `perf/thresholds.json` 里 `real_*` 的基线。
- 2026-11-28 之前的参数是用全部 105 笔真实记录调的，所以现在的 `user/test` 对它们不完全是“没见过”的数据；之后的调参只用 train。

### 个人词库评测

```sh
swift build -c release
D="${SWIPEBOARD_EVAL_DIR:-$HOME/Working Bench/SwipeBoard-data}"
.build/release/swipecheck --learn-replay --trace zongyi --trace 'how are you' "$D/user/train"
.build/release/swipecheck --learn-replay --context "$D/futo/futo-dev-1000.jsonl"
.build/release/swipecheck --learn-replay --trace zongyi --trace 'how are you' "$D/user/test"
.build/release/swipecheck --learn-replay --trace zongyi --trace 'how are you' "$HOME/Library/Application Support/SwipeBoard/daily"
```

- 每次命令从空词库开始，按参数顺序读文件或目录。目录内按文件名排序，文件内按行。每笔先用同一轨迹各识别一次，再把答案加进词库。分语言报告首选命中数、改对数和认错数。调参只跑 train 和 FUTO dev。评分时重新从空词库跑 test，词库只看见 test 里已经评分的笔。
- 日常数据已打乱，按文件里的顺序回放，结果会随文件顺序变动。答案也可能来自首选推断。数据仓库有 `daily/train`、`daily/test` 时可分别传这两个路径。FUTO 子集已随机抽样，也没有作者编号，整个 dev 回放共用一份词库，用来看混合作者时的影响。
- `--trace 答案` 可重复传入。每次出现在数据里时会列出两种首选，以及单独预先确认该答案 8 次后的首选。预学用另一份词库，数字不计入准确率。回放把每笔答案当作一次确认，文件里的标签无法还原每次退格、确认的时机和同一次改正标注了几笔。

英文词对用按会话抽样的 FUTO 回放。原始文件和转换结果放在评测数据目录，`RAW` 指向原始 `dev.jsonl`、`test.jsonl` 所在目录。

```sh
nice -n 10 swift build -c release -j 4
nice -n 10 python3 scripts/futo-to-sessions.py "$RAW/dev.jsonl" "$D/futo/futo-pairs-dev.jsonl" 2000 1 --by-session
nice -n 10 .build/release/swipecheck --learn-replay --pairs --context "$D/futo/futo-pairs-dev.jsonl"
nice -n 10 python3 scripts/futo-to-sessions.py "$RAW/test.jsonl" "$D/futo/futo-pairs-test.jsonl" 3000 1 --by-session
nice -n 10 .build/release/swipecheck --learn-replay --pairs --context "$D/futo/futo-pairs-test.jsonl"
```

- `--by-session` 固定种子选会话，按时间排好，同一句里词序相邻且间隔少于 20 秒时才保留上一词。`--pairs` 每个会话用两份空词库，分别只学单词、同时学单词和词对。当前笔先评分，再用答案确认一次。预测命中率只统计有标注上一词的英文笔画，匹配当前笔的第一个词。用户采样没有上一词标注，可用来测笔内词对。

### 个人词库在 App 里怎么接的

- 启动时 `loadLearnedWords()`。收起键盘、清除时在后台队列 `saveLearnedWords()`，退出时等保存完。内容有变动才写盘。`~/Library/Application Support/SwipeBoard/learning/words.json` 的 v2 格式保留 `english`、`pinyin` 原计数，新增 `englishPairs`。载入 v1 时从空词对开始，第一次改动后写成 v2，先在同目录保留 `words.v1.json`。已有备份时保留原备份。
- 英文用已确认的上一词接当前笔首词，也学同一笔内相邻的词。两端都要符合原来单词学习的格式。一次确认里的同一对只记一次，紧接着整词退格扣一次，计数范围 0–8。每次确认刷新顺序，超过 512 对时淘汰最久未确认的一对。清除词库清除所有词对，忘词也会移除相关词对。
- 词对至少确认两次才参与解码和预测。解码从二元组代价减去 `0.65 × ln(次数)`，首词仍按 65% 二元组和 35% 一元词频混合。推荐按语料条件概率排序，已达门槛的词对增加 `0.015 × 次数`，第二次增加 0.03，最高 0.12。
- `wordLearningIsSecure`：设置里关了、系统安全输入开着、焦点是密码框、焦点状态还没读出来或读失败，都返回“不安全”（不学也不用）。焦点状态缓存在 `AppDelegate.focusSecure`，焦点变化、切换 App、点鼠标、显示键盘时清空并在后台重读（和日常记录共用 `DailyRecorder.focusedIsSecure`）。测试平台运行期间换成恒为“不安全”，结束时恢复。
- 重新判定输入焦点时，丢弃未确认的学习记录，并撤下已显示的个人候选、推荐和实时首选。焦点变化后才返回的个人解码结果会作废，原笔画在识别队列用通用词表再算一次。密码框和未知焦点只使用通用语料。点旧个人候选时也会检查焦点。
- 一笔拼音拆成多段时，先把各段的个人加分去重求和，再除以总段数。例如 `ni + ni` 只取一份 `ni` 的加分，再除以二。拼接后命中词表的，确认和撤销都记在整词上。未命中时保留原分段。已有计数沿用原格式。
- 中文分笔学习。点候选栏选对应的词，点空格选系统首选一次。设置里的「大屏模式 → 远看提示 → 在空格键上显示拼音首选词」默认关闭，只改变显示。按下候选按钮前核对本轮输入、前台进程、输入源、焦点和候选，失败不补发按键。AXPress 成功后，`systemCandidateSelection()` 回调核对输入版本和学习权限，完成学习后断开编辑上下文。普通空格和数字键仍按原单元学习。
- 连滑两笔或三笔时，暂存已接受的拼音。拼在一起是词表里的整词，且选中的汉字完整匹配其中一条提示时，只给整词加一次。分别点选两个单字时，临时保留上一字做匹配。同一拼音和同一汉字提示每出现两次，额外给整词加一次。待重复的记录只在内存中保留拼音和提示编号，最多 512 项，重启或清除词库后丢弃。写盘仍使用 v2 的 `pinyin` 计数。合成回归见 [SplitPinyinChecks.swift](../Sources/swipecheck/SplitPinyinChecks.swift)。
- 用 `--probe-*`、`--bench-*` 或 `--test-bench` 启动时跳过默认个人词库的读取和保存。验证学习时用 `SWIPEBOARD_LEXICON=临时文件` 指定专用词库。探针按普通输入的学习规则读写该文件。`--probe-frames` 往 TextEdit 滑完，临时文件里应有 hello、world、this。密码框里的滑动不应更新计数。
- 读词库失败（文件坏了、版本不认识）时本次运行不写回，原文件保留。
- 焦点监听（`FocusFollower`）一直开着，每次焦点变化都重读“是不是密码框”（按 Tab 换进密码框也能察觉）；只有打开“跟着输入框”才弹出、挪动、隐藏键盘，也才让 Chrome、Electron 打开辅助功能支持。换到别的 App 时作废上下文（撤销 / 重做删词不会发到新 App）。

### 日常记录

菜单“记录日常滑动”打开后（默认关），日常使用的滑动记到本机 `~/Library/Application Support/SwipeBoard/daily/`。代码在 `DailyRecorder`（App）和 `ImplicitLabeler`（SwipeCore，规则有自检）。

- 答案从操作推断，每笔记下来源：`picked`（点了候选）、`accepted`（滑完接着打字、没改）、`reswiped`（退格删掉后重滑的词）、`typed`（退格删掉后手打的词）。移动光标、滑动删词、撤销、切换语言、在键盘外点鼠标、收起键盘时，未定的笔全部丢弃。
- 脱敏：只记滑动笔画（轨迹、时间、候选、答案、来源），点击的键不记；焦点在密码框（系统安全输入开着或焦点是密码框，判断不出来也算）整笔不记；答案每个词（拼音每个单元）都要在词表前 2 万；不记上一个词、App、窗口、前后文字和时刻；文件按日期分，每次写入打乱整份文件的顺序。
- `accepted` 只说明用户没改，认错了没发现的也算进来，而且只有认对的才会被接受，用来评测会把准确率估高。日常数据主要用来调参和找难例（`reswiped`、`typed`、`picked`），评分仍以测试平台的采样为准，暂不进门禁。
- 进数据仓库：`python3 scripts/collect-daily.py` 先列清单（每个词几次）给用户过目，不想收的词用 `--drop 词1,词2` 去掉，确认后加 `--apply` 按轨迹哈希分进 `daily/train`、`daily/test`，并删掉本机记录。

调试用的环境变量（只在评测工具里生效）：`SWIPE_SAMPLES_PER_KEY`、`SWIPE_BACK_WEIGHT`、`SWIPE_PAUSE_WEIGHT` 覆盖对应参数；`SWIPE_SHRINK=0.75` 让合成轨迹整体缩小。

## 性能检测（新功能推送前跑）

```sh
python3 scripts/perf-check.py            # 检测，超标且没有有效放行时退出码为 1
python3 scripts/perf-check.py --record   # 同上，并把结果追加到 perf/history.jsonl（和功能一起提交）
```

- 检测内容：输入逻辑检查全部通过；加载耗时、内存；中英文各 300 笔固定合成轨迹（固定种子，每次一样）的识别耗时（中位数、95% 分位、最长）和首选准确率；离屏测每个操作的主线程耗时（2380 px 宽；滑动每步、点键、切换大小写 / 符号层 / 语言、大屏模式下切换语言、第一次使用时的切换和划过、松手出候选、整块重画，上限按 120 帧的 8.3 ms，大屏切换语言是 2 ms，第一次使用是 1.5 ms）、松手到出字的总耗时、App 包里紧凑格式的词表和文本是否完全一样（`packed_mismatch`，必须为 0）及读入耗时，以及有没有漏画（每个操作后把各层图层里的图拼起来，和按现在的状态整块现画的逐像素比较；再把键盘切到每种样子，比较缓存的按键底图）；真实数据首选准确率（用户评测集英文、中文，FUTO test 3000 笔，需要评测数据，找不到时标成“未测”）。约 2 分钟（FUTO 占 1 分多钟），不需要权限，也不启动键盘界面。
- 与旧版解码器逐笔对比（`--decoder-equivalence`，冻结的参考实现是 `Sources/swipecheck/ReferencePathDecoder.swift`）在关闭新版评分规则（`PathDecoder.Params.disambiguationOff()`：首尾键权重、Huber 键距、拐角重排、拼音个人加分平均）的参数下做，必须 0 差异，确认这几项以外的解码没变。默认参数的识别结果由准确率指标把关，其中 `futo_dev_top1_pct`（FUTO dev 1000 笔）是加这几项时新开的。不要为了迎合新结果去改冻结的参考实现。
- 用户评测集很小（英文 37 笔、中文 20 笔），只能发现明显退步；2026-11-28 把词频权重调坏做反向验证时，FUTO 和合成集都报了超标，用户评测集各少对 1 笔、刚好没超。中文没有 FUTO 那样的大数据集，多录中文最有用。
- 阈值在 `perf/thresholds.json`：耗时类约为基线的 1.5 倍（重画类上限 8.3 ms），准确率比基线低 2 个百分点。最长耗时受机器负载影响大（同一台机器连跑 50–109 ms），只设宽上限。改阈值要在提交说明里写理由。
- 超标但有正当理由时，在 `perf/waivers.json` 加一条放行：`{"metric": 指标名, "allow": 放宽到的值, "reason": 理由, "expires": "YYYY-MM-DD"}`。理由为空、到期日不是合法日期（如 `never`）或已过期、实测值超过 `allow`，都不算放行。缺失、负数（测量失败）的指标、或一项逻辑检查都没执行，都算不通过。
- 准确率变了说明算法或词表变了：是有意的改进就更新阈值和基线，否则就是回归。
- 合成集抽样用的词单固定在 `perf/synthetic-words-en.txt`、`perf/synthetic-words-zh.txt`（文件不在时 `--perf` 从当前词表前 5000 个重新生成）。英文词单 2026-11-28 换开放数据时重做过：取新旧两份词表前 5000 个都有的词（3928 个），只从某一份词表取会偏向那一份（旧网页词表的词单上，新表 69.7%、旧表 75.0%；中性词单上 67.3% 对 67.0%）。换词表时照这个办法做，用中性词单对比新旧两份。以前每次从当前词表抽，改词表就换了一批样本（清理缩写时 75.0% → 69.3%，其实是样本变了）。词单里的词后来从词表删掉了会算错，这是删词的真实代价。要换词单就删掉文件重跑，并同时更新 `perf/thresholds.json` 的基线。
- 加载内存单独看：`swipecheck --load-profile App资源目录 [--json 文件]` 按 App 启动的顺序加载，报每一步的内存、耗时、各数组字节数、第一笔和稳定后的识别耗时，以及映射的页被系统丢掉后的识别耗时。每次用新进程。`footprint` 会漏算被释放又重新用上的 malloc 页，前后对比看“脏页”。
- 结果会和 `perf/history.jsonl` 的上一条比较。以后可以接到 CI。
- 单项：`swipecheck --perf [--json 文件]`；`SwipeBoard --bench-draw 文件`（环境变量 `BENCH_DRAW_WIDTH` 改宽度，`BENCH_VERBOSE=1` 打印每次切换的耗时，`BENCH_DUMP=文件夹` 把第一次漏画的两张图存成 `shown.png`、`fresh.png`；`SWIPEBOARD_SLOWDRAW=0.1` 把每层超过 0.1 ms 的重画写到标准错误，和 `BENCH_VERBOSE` 的输出按时间交错，能看出某个操作那一帧现画了哪几层；`BENCH_SCALE=2` 按 2 倍像素测，配 `BENCH_DRAW_WIDTH=530` 就是真实窗口里大屏模式键盘的像素，门禁用默认的 1 倍）。
- 测速没有 run loop，autorelease 的对象不会自己放掉：每一步、每次定时器、每次生成位图（`PaintView.draw`）都包在 `autoreleasepool` 里。2026-11-29 前没包，`NSGraphicsContext` 攥着画过的每张位图，进程跑到后面占 6 GB 以上，整块重画越跑越慢（门禁 `draw_full_ms` 测到 6–9 ms）。新加的测速代码同样要包。
- 缓存的图占的内存（`draw_cache_mb`）：每个检查点把各种缓存的图加起来，取最大，输出里写着出现在哪一步、各占多少。虚拟时钟驱动，每次一样；变了说明缓存的样子或上限变了。
- 按键底图层（`keysView`）不含顶栏区域（`KeyboardView.keysFrame`），按层和 Shift 缓存，中英文共用：两种语言的底图只差地球键上的字样，底图在地球键那块（`globeHole`，顶边让出上一排键投影的余量）挖空成透明，由子图层 `globeLabelView` 按语言补上（`globeLabelCache`，一张只有一个键大），切换语言只换这一小块。每个像素只来自其中一层，所以拼起来和整张现画的一样。和裁顶栏一样，高度不是整数 pt 时（只有 `--snapshot`）不挖：截图（cacheDisplay 合成各层的图）里两层的接缝落在半个像素上，会差一行像素。测速在深色、浅色外观，普通、大屏、高对比下，把每种语言的小写、Shift、大写锁定、符号层的“底图 + 地球键那块”和整块键盘大小的整张图逐字节比较，并逐字节比较两种语言的整张底图（不同的像素必须都在挖空的那块里；`BENCH_VERBOSE=1` 打印不同的像素数和范围），不一样计入 `draw_stale_px`。大写锁定和 Shift 的底图只差 Shift 键上的符号，共用一张，由 `lockLabelView` 在键中间不透明的部分盖一小块。
- 浮起的键和放大字母分两层：底子加投影（`ShadowBase`，同尺寸的键共用一张，整张画完再裁掉透明边；投影的模糊随画布大小变，不能直接改小画布），上面盖字周围的一小块（`glyphRect`）。这一块全在底子不透明的部分里，自己也不透明，所以叠起来和整张画的逐字节一样，没有半透明合成的舍入误差。字放不进不透明的部分时（字号特大的个别键）和浮起时按下的键（描边压在投影上）还是整张画。测速在深色、浅色外观，大屏、高对比，三种字号下，把每个键浮起、按下和每个放大字母与整张画的比较（分层的逐字节，整张的允许差 1），并检查底子裁掉的边全透明，不一样计入 `draw_stale_px`；分层的不到一半也算不通过。改了键上的字号、字体、排版，这项会报哪个键的字被裁了。
- `--bench-draw` 的提前画图走窗口里同一段调度代码（`KeyboardView.scheduleKeysPrewarm`：停手 0.3 秒后开始，之后每 0.03 秒一张），只是把时钟和定时器换成虚拟时钟（`BenchClock`，通过 `KeyboardView.prewarmClock` 注入）：时间只在“空闲”时往前走，每画一张多走 10 ms（真实窗口里一张的耗时）。调度坏了（比如定时器不触发、停手判断错），测速里同样画不出图。
- 切换语言（`draw_lang_big_max_ms`）按真实使用来测：先滑一个词（候选栏有候选），停手 1 秒，光标停在地球键上再按。
- 第一次使用（`draw_first_toggle_max_ms`、`draw_first_hover_max_ms`）：收起再显示键盘（缓存全清），空闲 1 秒后第一次切符号层、Shift、语言（之间空闲 0.3 / 0.8 秒），大屏模式空闲 4 秒后第一次划过每个键、点每个字母。改了提前画图的先后或节奏，这两项会变；漏了某张图，这两项会报出现画的那一帧。输出里还有各缓存占的内存，以及显示后空闲 4 秒提前画图的张数、共占主线程多久、最长一张（`draw_prewarm_count`、`draw_prewarm_total_ms`、`draw_prewarm_longest_ms`，只记录不设阈值）。
- 上面这些帧另外检查有没有用上提前画好的图（`draw_prewarm_miss`，必须为 0）：每层没用缓存、现画一张图时 `KeyboardView.onFreshRender` 会报一声，这些帧里现画了按键底图、浮起的按键小图、放大字母或没有底的顶层就算一帧；普通（不浮起）的按键小图很便宜、不提前画，不算。耗时阈值只能发现慢，这项直接查缓存。2026-11-29 反向验证：让调度的定时器永不触发，三项耗时和这项（149 帧）都报超标。
- 测速最后有几项预画和缓存的回归检查（`DrawRegressions`，前四种是 2026-11-29 审核报的）：缩放窗口期间不预画、松手后重新计空闲；滑动中、删词中收起（收不到松手）后不出字、不留选区，重新显示后照常预画；2 倍屏按住键换到 1 倍屏后各层图的像素尺寸、范围对齐都对（用 `PaintView.fallbackScale` 加 `viewDidChangeBackingProperties` 模拟换屏，宽 530 pt）；关掉再打开“弹出放大字母”后重新预画；浮起、弹出放大字母时收起，重新显示后再浮起、按下同一个键，底子还在。调度类的没通过计入 `draw_prewarm_miss`，尺寸、漏画类的计入 `draw_stale_px`，输出里逐条写着哪项没过。改前跑这几项全部报出（9 项预画、7 项绘制）。滑动中收起时实时首选已经排上、结果迟到（收起、展开、下一笔已经在滑之后才送达）：气泡不显示上一笔的结果，下一笔的实时首选照常出来。
- `SwipeBoard --check-logic`：App 这一层的无界面检查（`AppLogicChecks`，不显示窗口、不发按键、不读写设置），`perf-check.py` 把它的 `ok` / `FAIL` 和 `swipecheck` 的一起计数。现在有：滑动删词中收起（同一 App 收起只发一次取消选区；切到别的 App 后收起什么都不发；选区是空的不发；重开后在另一个 App 删词正常、前一次迟到的预览不显示），用记录每个按键发给哪个假前台 App 的 sink 和注入的前台 App（`DeleteTarget`）；移动键盘中收起（`KeyboardPanel` 的拖动状态、松手轮询、移动监听、排着的甩出判断都清掉，之后松手不保存位置、不收起成小图标，重新展开再拖时旧回调不影响新的一次），系统拖动、鼠标按键、保存位置都换成假的（`startSystemDrag`、`isMouseDown`、`savePlacement`）；滑动轨迹的彗星尾（`TrailChecks`，假时钟）：半宽从尾到头单调变粗、尾端为 0，只画最近 0.28 秒（快一倍尾巴长一倍），松手 0.1 秒圆头和尾巴都在缩、0.3 秒后路径为空且定时器停掉，按着不动只剩圆头且定时器停掉，画圈自交时中心线和两侧的采样点按 nonzero 都在路径里（对照 even-odd 有空洞）、每个子路径面积都为正，点击不画、收起时清空。2026-11-29 反向验证：去掉时间窗、改成等宽、松手不开定时器、定时器永不停、多边形方向反过来、拐角不补，各自都有检查报 FAIL。实时首选限频（`LivePreviewBench` 的虚拟时钟，英文 3 个词各滑两遍）：停住后在一个间隔内补算到最后的位置、气泡的字和到这一点为止的完整识别一样，两次开始识别至少隔一个间隔，识别次数比不限频至少少三分之一，松手后不再开始识别，限频和关掉实时首选时松手出的字和不限频一样，关掉实时首选时不识别；2026-12-12 反向验证：去掉停手补算的定时器，第一项报 FAIL；默认值改成 4 ms / 0.01 键宽，识别次数那项报 FAIL。实时首选的省算搜索（`PathDecoder.recognizeTop`，中英文的单词和一笔两三个词的长轨迹）：滑动途中每隔几个点和完整识别比一次，字必须相同；带加到上限的个人词库、上下文和常见词对时，单元、提示、分数也必须相同；CPU 不超过完整识别的 70%。2026-12-24 反向验证：剪枝界线不算拐角罚分、beam 收窄到 300、不给个人词库的加分留余量，都有“相同”那几项报 FAIL；改回完整搜索，CPU 那项报 FAIL。触控板设备恢复（`TrackpadChecks`，私有框架和 IOKit 换成假的，延迟执行手动推进）：通知到了但设备暂时没进列表（空列表、只枚举到一部分）会重试到启动；冷启动启动失败会重试；一直取不到时重试 3 次后停下；没有触控板时不重试；真断开的设备停掉、不重试；连续通知合成一次；重取时旧设备迟到的抬手不算轻点；探针按设备记帧时，断开前的帧算在那块设备上，停掉之后才送来的算 stale，关掉后不再记。重试的判断：启动失败，或者启动成功的比系统登记的 `AppleMultitouchDevice` 少。2026-12-03 反向验证：重试只看启动失败、只在空列表时重试、去掉“启动失败”这一条、冷启动不给重试次数、不减次数、不合并通知、不停旧设备、不清触点、不区分停掉的设备、关掉后照样计数，以及去掉检查里的第一次扫描，各自都有检查报 FAIL。触控板设备恢复（`TrackpadChecks`，私有框架和 IOKit 换成假的，延迟执行手动推进）：通知到了但设备暂时没进列表（空列表、只枚举到一部分）会重试到启动；冷启动启动失败会重试；一直取不到时重试 3 次后停下；没有触控板时不重试；真断开的设备停掉、不重试；连续通知合成一次；重取时旧设备迟到的抬手不算轻点；探针按设备记帧时，断开前的帧算在那块设备上，停掉之后才送来的算 stale，关掉后不再记。重试的判断：启动失败，或者启动成功的比系统登记的 `AppleMultitouchDevice` 少。2026-12-03 反向验证：重试只看启动失败、只在空列表时重试、去掉“启动失败”这一条、冷启动不给重试次数、不减次数、不合并通知、不停旧设备、不清触点、不区分停掉的设备、关掉后照样计数，以及去掉检查里的第一次扫描，各自都有检查报 FAIL。少发跨进程辅助功能调用（`FocusChecks`，辅助功能元素换成数调用次数的假元素 `FakeElement`）：14 种焦点元素（文本框、文本区域、搜索框、读不到光标、没有选区、按钮、网页区域、地址栏下拉建议、列表行、网页里可编辑的 AXGroup、值可改没选区的 AXGroup、没有角色、有位置没大小、没有位置），各在批量读正常、缺的格是 kCFNull、批量读整个失败三种情况下，`FocusReader.info` 的角色、能不能输入、输入框和以前的读法（`legacyInfo`）一样，能输入时光标也一样，`--probe-focus` 的读法四项都一样，并核对每种的调用次数；密码框判断（`FocusSecureTracker`，读取换成手动推进的假后台）：键盘显示时换到密码框先作废再读出 true，隐藏时不读、值是 nil、显示键盘时一定读，迟到的旧结果不算，随机 2 万步和“每次都读”的以前做法对照，键盘显示的每一步值都一样，任何一步都没有“现在 false、以前不是 false”。2026-12-12 反向验证：键盘显示着换焦点也不读、不读时不作废、显示键盘时只看窗口可见、批量读的错误格不换成 nil、能输入时不读光标、不问值能不能改，各自都有检查报 FAIL。
- 滑动轨迹（`TrailView`）是 `CAShapeLayer` 填充的一条路径：每段一个梯形，拐角外侧补三角形（超过 15° 补圆），头上一个圆，方向一致，nonzero 填充成并集。曲线按弯曲程度细分（偏离不超过 0.25 pt，直的不分）。点带时间戳，尾巴随时间缩短时开 120 Hz 定时器（common 模式）只重算路径，形状不再变就停。路径只由点、时间、松手时间和最后一次更新图层用的“现在”（`renderTime`）决定，`draw(_:)` 和 `drawLayerState` 都用它，所以 `draw_stale_px` 照样能比较轨迹层。
- 松手到出字（`release_*_p50_ms`）的每一笔都要识别完、候选栏出了新候选，做不到的计入 `release_incomplete`（必须为 0），否则耗时测的是空跑。2026-11-29 反向验证：松手不发识别时 `release_*_p50_ms` 是 0.0（照样“达标”），`release_incomplete` 是 24（全部 24 笔）。
- 顶层重画时先铺一张提前画好的“底”（拖动条和几个按钮，`topBase`），再画候选文字。`--bench-draw` 把铺底生成的图和整个现画的逐字节比较，不一样就计入 `draw_stale_px`。截图（`--snapshot`）不走铺底，照常整个现画。`release_*_p50_ms` 是松手到出字的总耗时（识别在窗口里是后台的，这里计入），基本等于识别耗时。
- 离屏测速连续跑时 CPU 是热的，数字比真实使用乐观（2026-11-29 实测真实窗口里同样的画图慢 5–10 倍），只用来发现退步。改了绘制或图层结构之后，屏幕亮着时用 `--probe-frames` 测真实帧率。

## 测试平台的记录格式

每次测试一个 JSONL 文件，一行一个事件：`session`（题组、键盘面板大小、版本，以及 `device` 输入设备 `trackpad` / `mouse`；中文题有 `zhPath`，默认 `system-pinyin`，独立中文为 `direct-chinese`；练习题有 `split` 和题库版本 `corpus`）、`prompt`、`stroke`（`points` 是 `[x, y, 毫秒]` 的列表，`candidates`、`committed`，采样时有 `label`）、`tap`、`pick`、`language`、`cursor`、`deleteWords`、`undo`、`text`（打字和练习时本窗口输入框的内容：已上屏的 `committed` 和系统拼音还在拼的 `marked`，变了才写）、`submit`（题目、打出的文字、用时、编辑距离，练习时 `auto` 表示打对自动提交）、`skip`、`end`。只存在本机。2026-12-20 之前的记录没有 `device` 和 `text`。

### 中文打字练习

测试平台里的“中文打字 练习1–4 / 测验A–D”是金山打字式的练习（`mode` 为 `drill`）：每轮 12 条短语加一段 4 句，约 100 字。打过的字标绿或标红，当前字加底色，窗口底部实时显示速度和准确率；打对自动换下一条，回车可以带着错提交。开始前在工具栏选输入设备（触控板或鼠标，记在设置里）。

- 题库：`scripts/typing-corpus-zh.txt`（手写，只有汉字），`python3 scripts/make-typing-corpus.py` 生成 `Sources/SwipeBoard/TypingCorpus.swift`。读音先查拼音词表，查不到再用 macOS 的汉字转拼音，两边不一致的词会打印出来人工核对。练习轮是 dev，可以拿来调参；测验轮是 test，只在定方案后做对比。测验轮的短语不和 direct-zh 原型的自编搜索表重复（`--check-overlap` 检查）。
- 每做完一轮，成绩追加到 `~/Library/Application Support/SwipeBoard/typing-history.jsonl`（不放在 `sessions/` 里，免得 `--replay` 读到），结束时显示同一轮、同一设备最近几次的速度。
- 成绩和逐笔标注：`python3 scripts/typing-report.py` 按设备、中文方式和划分汇总速度、准确率、每个位置第一笔的首选命中率、重滑、点拼音候选和退格。`--labels 文件夹` 把能确定答案的笔写成 `swipecheck --replay` 能读的文件，`labelSource` 区分输出就对（`output`）、点拼音候选改对（`pick`）、重滑改对（`reswipe`，重滑可能只滑了一部分，评测时可以去掉）。标注规则见脚本开头，`--self-check` 用构造的记录检查规则。这些笔不在固定评测集里，要进门禁时另外定。
- 直接选汉字做好后，两种方式用没打过的测验轮交替做，比较同一设备上的速度。

## App 的调试开关

不需要屏幕的：编译、`swipecheck`、`perf-check.py`、`--bench-draw`、`--snapshot`（都是离屏）。需要屏幕的：下面的 `--probe-*` 和测试平台自检。用户开发时可能关掉显示器（保留 `caffeinate`）：这时截屏是黑的；`--probe-native-drag` 发真实鼠标事件会把显示器唤醒；锁屏后往别的 App 打字、读系统候选也做不了。所以需要屏幕的检查攒到一起做，做之前先告诉用户。

| 开关 | 作用 |
|---|---|
| `--show` | 启动时显示键盘 |
| `--test-bench` | 启动时打开测试平台 |
| `--snapshot out.png 词 [--zh] [--fake-system]` | 离屏画一张键盘截图（模拟滑动一次），不需要权限 |
| `--bench-selftest` | 用合成轨迹走一遍测试平台（英文采样、英文打字；有系统拼音时加中文采样和中文练习第 1 题），记录挪到 `sessions/selftest/` |
| `--probe-ime 文件` | 在前台 App 里打出 `nihao`，读系统候选、选中第 1 个，结果写到文件 |
| `--probe-gesture 文件` | 启动 3 秒后写出触控板设备数和收到的触点帧数（一行）。`PROBE_GESTURE_WATCH=秒`：接着每秒追加一行（启动成功的设备数、系统登记的 `AppleMultitouchDevice` 数、每块设备这一秒的帧数，内建 / 外接靠私有函数 `MTDeviceIsBuiltIn` 区分，停掉的旧设备还送来的帧记作 `stale`），每次重取设备再追加一行（原因 start / notify / wake / retry、列表里几个、启动了几个、要不要重试），记满这么多秒为止。用来看蓝牙重连、唤醒后能不能恢复。帧只在摸触控板时才有 |
| `--probe-delete-preview` | 启动 2 秒后模拟按住退格往左滑 1.3 个键宽（环境变量 `PROBE_DELETE_KEYS` 改距离），停 4 秒再松手，用来截图检查删除预览。松手时会真的删掉选中的文字，只在测试用的文档里跑；键盘要显示着（配 `--show`）。`PROBE_MOVE_END=格数` 先把光标右移到末尾；`PROBE_UNDO_REDO=1` 配 `PROBE_MARK=路径`：松手后依次按撤销、重做按钮，每步之后写 `路径.1`（删完）、`.2`（撤销完）、`.3`（重做完），脚本在标记出现后读 TextEdit 的文字比对 |
| `--probe-native-drag 文件` | 发真实的鼠标事件拖动键盘，检查慢拖（照常移动、保存位置）、从中间快甩且松手时还在动（收起）、快甩后停 0.6 秒才松手（不收起）、快速挪一段中途停住（不收起）、强制按三指拖移判断的减速停住（不收起）和突然停（收起）、拖出边缘（收起）、沿对角线拖右上角缩放（宽度、右上角跟着鼠标、左下角不动、快照移除、位置保存）、左上角隐藏按钮（按下移开不隐藏、点一下隐藏）共十项。除标明三指拖移的两项，都强制按“没开三指拖移”判断，不受本机设置影响，结果写到文件。会移动真实光标；结束后恢复键盘位置。配合环境变量 `SWIPEBOARD_DRAGLOG=文件`（`open --env`）追加记下每次拖动收到的事件、三指拖移设置、甩的判断（最后一段速度、峰值、推算位置）、收起原因 |
| `--probe-daily 文件` | 检查日常记录：正常接受、点候选、密码框里（会开一个带密码框的小窗口并拿到焦点）、罕见词四种情况。必须配 `SWIPEBOARD_DAILY_DIR=文件夹`（`open --env`），不碰真正的记录；结束后恢复记录开关 |
| `--probe-frames 文件` | 前台要有一个空白文本框（如 TextEdit 新文档）。发真实鼠标事件：3 轮“滑 hello、马上点空格；滑 world、马上点句号和空格；Shift 后滑 this；符号层来回；切换语言来回”，同时用显示器刷新回调记每帧间隔，统计掉帧、最长的几次卡顿在哪个操作附近，以及主线程超过 8 ms 的几轮里画图和处理鼠标事件各占多少；最后写出识别出的词和应打出的文字（和文本框里的比对，TextEdit 会自动把句首改成大写）。`PROBE_IDLE=1`：不发事件只记 12 秒（看系统本身的掉帧）；`PROBE_BLOCK_MS=40`：每次松手后故意卡主线程（反向验证：应测出掉帧）。配 `SWIPEBOARD_SLOWDRAW=3`（`open --env`，`--stderr 文件`）把超过 3 ms 的单层重画写到标准错误（值是毫秒数；不是数字时按 3 ms） |
| `--probe-press [键]` | 前台要先放一个文本框（如 TextEdit），按键会打进最前面的 App。启动 2 秒后用真实鼠标事件按住这个字母键（默认 g）3 秒，用来截图检查按下的样子（大屏模式打开时是弹出的放大字母） |
| `--probe-big 标记文件` | 检查大屏模式（要先打开：`defaults write com.skywingjam.swipeboard bigScreen -bool true`，测完 `defaults delete`）。前台要有一个空白文本框。鼠标停在 g 上（浮起）后写标记 `hover`，按住从 w 滑向 t、途中停住写 `swipe`（实时首选气泡），松手后写 `done`；按标记截屏。注意：滑出的词在 TextEdit 里会弹出系统的自动更正提示，之后再用 AppleScript 操作 TextEdit 会卡住，两次探针之间 `killall TextEdit` 重开 |
| `-livePreviewInterval 毫秒`、`-livePreviewDistance 键宽`（启动参数，或 `defaults write com.skywingjam.swipeboard livePreviewInterval -float 毫秒`） | 实时首选（大屏模式滑动中的气泡）的限频，默认 16 ms、0.1 键宽：离上次开始识别至少隔这么久、指针离上次算到的位置至少挪这么远才再算；停住不动满一个间隔（或离上次开始已经 4 个间隔）就不看距离，最后的位置照样补算。`-livePreviewInterval 0` 是不限频（算完一次立刻排下一次，v0.2.5 及以前的做法）。启动时读一次，见 `LivePreviewThrottle` |
| `--bench-live-preview 文件` | 离屏比较实时首选的限频和搜索方式（不需要屏幕、权限）：中英文各 16 个单词、8 笔一笔两三个词的合成轨迹按每秒 9 个键宽、每秒 120 个事件，虚拟时钟，后台识别按实际花的 CPU 时间排队。每种参数写出每笔识别几次、滑动期间后台占一个核的百分比、气泡换字次数、理想的字变了到气泡显示出来的延迟（中位数、95 分位、最长）、字不对的时间占比（这些另按单词 `_single`、多词 `_multi` 分开报）、停手后有没有补算到最后的位置（`settle_mismatch` 必须为 0）。环境变量 `LIVE_BENCH_CONFIGS="16:0.1:full,16:0.1"`（逗号分隔的“毫秒:键宽”，后面加 `:full` 表示用和松手时一样的完整识别，交替跑）、`LIVE_BENCH_ROUNDS=3`、`LIVE_BENCH_WORDS=16`、`LIVE_BENCH_MULTI=8`、`LIVE_BENCH_VERBOSE=1`（每笔一行）。默认参数约 8 分钟；各轮只差零点几个百分点，`LIVE_BENCH_ROUNDS=1 LIVE_BENCH_WORDS=4 LIVE_BENCH_MULTI=2` 约一分钟 |
| `--probe-theme` | 先用深色外观显示，2 秒后把本程序的外观换成浅色（模拟系统外观在运行中切换），用来截图检查主题跟着换 |
| `--settings` | 启动时打开设置窗口 |
| `--probe-dictation-menu 文件` | 启动 2 秒后，在前台 App 的菜单里找听写相关的菜单项，写下路径、标题、标识、是否可用（不按，不开麦克风） |
| `--probe-dictation-press 文件` | **会开麦克风**，要用户同意。启动 2 秒后按一次语音输入，3 秒后再按一次，写下每次的结果；第一次按下后写标记文件 `文件.mark`（方便截图）。`PROBE_ONCE=1` 只按一次，`PROBE_ACTIVE=1` 当作已经在听写（用来停掉开着的听写） |
| 环境变量 `SWIPEBOARD_FAKE_NO_HANDY=1` | 当作没装 Handy（检查设置里的提示） |
| `--probe-wispr 文件` | 读 Wispr Flow 的免手持快捷键，启动 2 秒后模拟按一次（开始），`PROBE_TALK` 秒后（默认 6）再按一次（结束）。会开麦克风，只在用户在场时跑 |
| `--probe-hold 键` | 显示键盘 1.5 秒后按住这个键不松开（看真实窗口里按下、弹出放大字母的样子）。量颜色要读截图的原始像素值：转成 sRGB 再比会被显示器配置文件放大（2026-11-28 踩过） |
| `--probe-focus 文件` | 读前台 App 获得焦点的元素：角色、输入框和光标的位置写进文件，并在屏幕上画出来（红框输入框、蓝框光标）3 秒供截图对照；画好后写 `文件.mark`。`PROBE_DELAY=秒` 改启动后的等待（默认 2）。还会用以前的读法（每个属性单独读）再读一遍，写一行“和以前的读法一致 true/false”，不一致时写出以前读到的；用来在真实 App 里确认批量读和以前一样（两次读之间光标、输入框可能刚好变了，不一致时再跑一次） |
| `--probe-ax-count 文件` | 数本程序发出的跨进程辅助功能调用（`AXCount`）：照常运行（不显示键盘、不发按键），每 2 秒把累计结果写进文件，`PROBE_SECONDS=秒`（默认 60）后写最后一次并退出。文件里有总数、按来源（`follow` 跟着输入框、`follow.focused` 换 App 读焦点、`secure.learning` / `secure.daily` 密码框判断、`fullscreen` 全屏检测）的合计、每种调用的次数，和触发它们的事件数（`event.focusChange`、`event.click`、`event.appActivated`、`event.secureRefresh` 等），以及键盘可见的采样比例。`event.secureRefresh.skipped` 是键盘隐藏时没读的密码框判断。用来对比改动前后；先退出正在用的 SwipeBoard，`-followFocus YES` 临时打开跟着输入框 |
| 环境变量 `SWIPEBOARD_FOCUSLOG=文件`（探针运行时不学用词，免得测试词进用户词库） | 跟着输入框：每次读到焦点元素都记一行（时刻、角色、能不能输入、范围），挪键盘、因离开输入框隐藏时再各记一行（App、角色、光标、输入框、键盘位置、是否盖住）。配 `-followFocus YES` 启动参数临时打开这个设置（不改保存的设置） |
| 环境变量 `SNAP_DICTATING=1`（配 `--snapshot`） | 截图里画听写中的语音输入按钮 |
| 环境变量 `SNAP_HOVER=hide\|grip\|undo\|mic`（配 `--snapshot`） | 截图里画指针停在这个按钮上的悬浮效果 |
| 环境变量 `SNAP_BIGSCREEN=1`、`SNAP_HC=1`（配 `--snapshot`） | 截图用大屏模式（字号“大”），加 `SNAP_HC` 再开高对比；`SNAP_LIVE_TRAIL=1` 轨迹按滑动中（没松手）的样子画（截图用假时钟，模拟滑动按真人速度每秒约 9 个键宽往前走，只画出最后约 0.28 秒那一截彗星，和真实滑动时一样，每次画得一样）；`SNAP_SPACE=1` 滑完再点一下空格（看下一个词推荐）；`SNAP_PRESS=字母` 最后按住这个键不松开（配 `SNAP_BIGSCREEN` 看弹出的放大字母）；`SNAP_LIFT=键名` 让这个键浮起（大屏模式，键名如 `t`、`space`、`globe`、`⇧`）；`SNAP_APPEARANCE=light|dark` 指定浅色或深色外观（默认跟系统）；`SNAP_SHIFT=once|locked` 滑完打开 Shift 或大写锁定，`SNAP_SYMBOLS=1` 滑完切到符号层；`SNAP_LAYERS=1` 不走 cacheDisplay 现画，而是像窗口里那样生成各层的图再拼起来（高度和窗口一样取整），改了分层、缓存时拿改动前后的这种截图逐像素比较。README 的配图（`docs/images/`）就是这样生成的 |
| `--render-banner 文件 [--zh]` | 画横幅（1280×640，2 倍像素）：README 顶部用，也可以在仓库 Settings → Social preview 上传成社交预览图（只能网页上传）。键盘按方案 A 合成毛玻璃（背景虚化 28 pt、饱和度 ×1.7、再盖主题底色） |
| `--dump-menu 文件` | 生成一遍菜单栏菜单，把每一项（含子菜单）的标题和勾选状态写进文件后退出（检查菜单文字，不用点开菜单） |
| 环境变量 `SWIPEBOARD_LANG=zh` / `en` | 强制界面语言（默认跟随系统首选语言：zh 开头用中文，其他用英文） |
| 环境变量 `SWIPEBOARD_FAKE_UNTRUSTED=1` | 设置窗口按“未授权”显示，并像第一次运行一样自动打开（检查授权引导的样子） |
| 环境变量 `SWIPEBOARD_APPEARANCE=light` / `dark` | 只强制本程序的外观（检查 D / A 主题），不改系统设置。配 `open --env` |
| `--probe-fullscreen 文件` | 前台要有一个普通窗口（如 TextEdit）。用本程序的辅助功能权限把它设成全屏 4 秒再退出，记下键盘有没有自动隐藏和恢复 |
| `--probe-drag 文件` | 模拟拖动缩放，记下每一步的耗时和 draw 调用次数；结束后恢复大小。环境变量 `PROBE_WIDTH=0.9` 先把键盘设成屏幕宽度的这个比例；`--probe-native-drag` 配 `PROBE_RESIZE_HOLD=秒` 延长缩放中途的停顿，方便截图 |

需要辅助功能权限的检查，一律放进 App 的调试开关里做。不要从终端直接调用辅助功能接口：macOS 会把请求算到终端所在的 App（如 T3 Code）头上并弹出授权窗口。

## 词表和数据

App 包里放的是打包时由这些文本算好的数据（`.bin`，见上面“构建和签名”），改数据只改文本。

| 文件 | 生成方式 |
|---|---|
| `Resources/words-en.txt` | `python3 scripts/make-words-en.py wordfreq.tsv en_full.txt 50000`：wordfreq 的词频，只留在字幕全集里出现至少 3 次的纯字母词；两字母词只留白名单里的，外加一小份黑名单（`nbsp`、`amp`、`aaa` 等）；取前 5 万 |
| `Resources/bigrams-en.txt` | `python3 scripts/make-bigrams-en.py work/wiki:0.5 work/tatoeba:0.5`：维基和 Tatoeba 各算 P(后一个词 \| 前一个词)，各占一半取平均；Tatoeba 里含 tom、mary 的词对不算（例句约定俗成的主角名，不去掉时 “and mary” 排第 3）；只留两个词都在词表里、次数至少 3 的词对，取前 30 万（要先生成词表） |
| `Resources/pinyin-zh.txt` | `python3 scripts/make-pinyin-lexicon.py zh_cn_full.txt dict.txt 60000`：字幕词频为主，jieba × 0.3 补充，繁体转简体后合并，pypinyin 注音，同拼音的词频相加，取前 6 万；需要 `pip install pypinyin opencc-python-reimplemented` |

英文的完整步骤（下载约 1.6 GB，计数约 5 分钟，只用 Python 标准库；下载的文件放仓库外）：

```sh
D=~/swipeboard-en-data   # 任意仓库外的目录
mkdir -p $D/work
curl -L -o $D/en_full.txt https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018/en/en_full.txt
curl -L -o $D/large_en.msgpack.gz https://raw.githubusercontent.com/rspeer/wordfreq/master/wordfreq/data/large_en.msgpack.gz
curl -L -o $D/eng_sentences.tsv.bz2 https://downloads.tatoeba.org/exports/per_language/eng/eng_sentences.tsv.bz2
# 维基文章导出的前 4 段（约 1.55 GB）。现在的词表用 20261101 版；旧版导出几个月后会被删掉，换成最新一版的前 4 段即可
for p in 1.xml-p1p41242 2.xml-p41243p151573 3.xml-p151574p311329 4.xml-p311330p558391; do
  curl -L -o $D/wiki$p.bz2 https://dumps.wikimedia.org/enwiki/20261101/enwiki-20261101-pages-articles$p.bz2
done
python3 -I scripts/wordfreq-to-tsv.py $D/large_en.msgpack.gz $D/work/wordfreq.tsv
python3 -I scripts/count-text-en.py $D/en_full.txt $D/work/tatoeba $D/eng_sentences.tsv.bz2
python3 -I scripts/count-text-en.py $D/en_full.txt $D/work/wiki $D/wiki*.bz2
python3 scripts/make-words-en.py $D/work/wordfreq.tsv $D/en_full.txt 50000
python3 scripts/make-bigrams-en.py $D/work/wiki:0.5 $D/work/tatoeba:0.5
```

下载地址：
- `en_full.txt`、`zh_cn_full.txt`：https://github.com/hermitdave/FrequencyWords（`content/2018/`）
- wordfreq `large_en.msgpack.gz`：https://github.com/rspeer/wordfreq（`wordfreq/data/`）
- Wikipedia 文章导出：https://dumps.wikimedia.org/enwiki/
- Tatoeba 英文句子：https://tatoeba.org/en/downloads
- jieba `dict.txt`：https://github.com/fxsjy/jieba（`jieba/dict.txt`）

## 用 FUTO 数据集评测

FUTO swipe.futo.org 数据集：Hugging Face `futo-org/swipe.futo.org`，MIT 许可，约 100 万次英文滑动（手机手指）。原始文件大（test 集约 270 MB），不进仓库。

```sh
# 下载 test.jsonl（评测用）和 dev.jsonl（调参用）
curl -L -o test.jsonl https://huggingface.co/datasets/futo-org/swipe.futo.org/resolve/main/test.jsonl
python3 scripts/futo-to-sessions.py test.jsonl futo-test-3000.jsonl 3000 1
.build/release/swipecheck --replay --context futo-test-3000.jsonl
```

转换好的 dev 1000 笔、test 3000 笔已放在评测数据仓库的 `futo/` 里，不用重新下载。

转换：FUTO 的坐标按三行字母区归一化，x × 10、y × 3 就是我们的键盘坐标；同一句里的上一个词作为上下文。调参用 dev 集，报告用 test 集，不要混用。

## 界面语言

界面文字中英双语，跟随系统首选语言（zh 开头用中文，其他用英文）。每处直接写两种：`tr("中文", "English")`（`Sources/SwipeBoard/L10n.swift`），不用 .strings 文件，加文字时两种一起写。只翻界面（菜单、设置窗口、测试平台、提示框、键盘上的提示）；调试探针、测速的输出是给开发看的，保持中文。测试平台的题组名称会写进记录文件，记录里保持中文，界面上显示翻译（`TestSet.displayName`）。README 默认英文（`README.md`），中文版是 `README.zh-CN.md`，改一份要同时改另一份。
