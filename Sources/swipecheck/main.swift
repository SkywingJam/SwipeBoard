import Foundation
import CoreGraphics
import SwipeCore

// 用法：swift run -c release swipecheck [--eval-only]
// 1. 输入逻辑的场景检查（失败则退出码 1）
// 2. 识别器在合成轨迹上的准确率

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if cond { print("  ok   \(msg)") } else { print("  FAIL \(msg)"); failures += 1 }
}

/// 记录输出的假文本框，带光标位置。
final class RecordingSink: TextSink {
    var text = ""
    /// 光标在第几个字符之后。
    var cursor = 0
    func insert(_ s: String) {
        let i = text.index(text.startIndex, offsetBy: cursor)
        text.insert(contentsOf: s, at: i)
        cursor += s.count
    }
    func deleteBackward(_ n: Int) {
        let k = min(n, cursor)
        let end = text.index(text.startIndex, offsetBy: cursor)
        text.removeSubrange(text.index(end, offsetBy: -k)..<end)
        cursor -= k
    }
    func pressReturn() { insert("\n") }
    func moveCursor(by steps: Int) { cursor = max(0, min(text.count, cursor + steps)) }
    /// 选区起点（nil 表示没有选区；选区是 selStart..<cursor）。
    var selStart: Int?
    /// 模拟 ⌥⇧←/⌥⇧→：从选区起点往回（或往前）按词移动，另一端固定在光标。
    func extendSelectionByWords(_ delta: Int) {
        let chars = Array(text)
        var i = selStart ?? cursor
        if delta > 0 {
            for _ in 0..<delta {
                while i > 0, chars[i - 1] == " " { i -= 1 }
                while i > 0, chars[i - 1] != " " { i -= 1 }
            }
        } else {
            for _ in 0..<(-delta) {
                while i < cursor, chars[i] != " " { i += 1 }
                while i < cursor, chars[i] == " " { i += 1 }
            }
        }
        selStart = i == cursor ? nil : i
    }
    /// 模拟 → 键：有选区时取消选区，光标留在选区末尾；没有选区时右移一格。
    func collapseSelection() {
        if selStart != nil { selStart = nil } else { moveCursor(by: 1) }
    }
    var selectedText: String {
        guard let s = selStart else { return "" }
        return String(Array(text)[s..<cursor])
    }
    func deleteSelection() {
        guard let s = selStart else { deleteBackward(1); return }
        let removed = selectedText
        var chars = Array(text)
        chars.removeSubrange(s..<cursor)
        text = String(chars)
        cursor = s
        selStart = nil
        undoStack.append((s, removed))
    }
    /// 模拟系统的 ⌥⌫：先跳过光标前的空格，再删到词首。
    private var undoStack: [(at: Int, text: String)] = []
    func deleteWords(_ count: Int) {
        var chars = Array(text)
        var removed = ""
        for _ in 0..<count {
            var i = cursor
            while i > 0, chars[i - 1] == " " { i -= 1 }
            while i > 0, chars[i - 1] != " " { i -= 1 }
            removed = String(chars[i..<cursor]) + removed
            chars.removeSubrange(i..<cursor)
            cursor = i
        }
        text = String(chars)
        undoStack.append((cursor, removed))
    }
    private var redoStack: [(at: Int, text: String)] = []
    /// 模拟 ⌘Z：把最近一次删词放回去。
    func undo() {
        guard let last = undoStack.popLast() else { return }
        cursor = last.at
        insert(last.text)
        redoStack.append(last)
    }
    /// 模拟 ⌘⇧Z：再删一次刚放回去的。
    func redo() {
        guard let last = redoStack.popLast() else { return }
        var chars = Array(text)
        chars.removeSubrange(last.at..<(last.at + last.text.count))
        text = String(chars)
        cursor = last.at
        undoStack.append(last)
    }
}

// 单独执行可能中止进程的坏数据检查，便于对照修复前的行为。
if let i = CommandLine.arguments.firstIndex(of: "--check-packed-case"), i + 1 < CommandLine.arguments.count {
    checkPackedData(CommandLine.arguments[i + 1])
    exit(failures == 0 ? 0 : 1)
}
if CommandLine.arguments.contains("--check-input-regressions") {
    try checkSplitPinyin()
    try checkPersonalFocus()
    try checkLexiconMigration()
    try checkTypedSymbol()
    try checkResourceFallback()
    try checkPackagedResources()
    try checkPackedChinese()
    try checkInstallBigrams()
    checkLexiconStartupNotices()
    checkFling()
    exit(failures == 0 ? 0 : 1)
}
if CommandLine.arguments.contains("--check-fling") {
    checkFling()
    exit(failures == 0 ? 0 : 1)
}

// --lexicon pinyin-zh：换成拼音词表，只跑准确率评测。
let lexiconName: String = {
    if let i = CommandLine.arguments.firstIndex(of: "--lexicon"), i + 1 < CommandLine.arguments.count {
        return CommandLine.arguments[i + 1]
    }
    return "words-en"
}()
let evalOnly = CommandLine.arguments.contains("--eval-only") || lexiconName != "words-en"
if let i = CommandLine.arguments.firstIndex(of: "--decoder-equivalence") {
    let args = CommandLine.arguments.dropFirst(i + 1)
    let paths = args.filter { $0 != "--extended-synthetic" }
    exit(try runDecoderEquivalence(paths: paths, extended: args.contains("--extended-synthetic")) ? 0 : 1)
}
if let i = CommandLine.arguments.firstIndex(of: "--climb") {
    try runClimb(arguments: Array(CommandLine.arguments.dropFirst(i + 1)))
    exit(0)
}
if CommandLine.arguments.contains("--decoder-timing") {
    exit(try runDecoderTiming() ? 0 : 1)
}
if let i = CommandLine.arguments.firstIndex(where: { $0 == "--check-replay-data" || $0 == "--update-replay-digests" }) {
    let args = CommandLine.arguments
    guard i + 1 < args.count else { print("用法：swipecheck \(args[i]) 评测数据目录"); exit(2) }
    do {
        exit(try checkFixedReplayData(root: args[i + 1], updateDigests: args[i] == "--update-replay-digests") ? 0 : 1)
    } catch {
        FileHandle.standardError.write(Data("评测摘要读取或更新失败：\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
// --perf [--json 输出文件]：性能和准确率快速检测（scripts/perf-check.py 调用）。
if CommandLine.arguments.contains("--perf") {
    let args = CommandLine.arguments
    let json = args.firstIndex(of: "--json").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    try runPerf(jsonPath: json)
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--load-profile") {
    let args = CommandLine.arguments
    guard i + 1 < args.count else { print("用法：swipecheck --load-profile App资源目录 [--json 输出文件]"); exit(2) }
    let json = args.firstIndex(of: "--json").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    try runLoadProfile(resources: URL(fileURLWithPath: args[i + 1]), jsonPath: json)
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--verify-app-resources") {
    let args = CommandLine.arguments
    guard i + 2 < args.count else { print("用法：swipecheck --verify-app-resources App路径 源文本目录"); exit(2) }
    do {
        let app = URL(fileURLWithPath: args[i + 1]), source = URL(fileURLWithPath: args[i + 2])
        exit(try verifyAppResources(app: app, source: source) ? 0 : 1)
    } catch {
        FileHandle.standardError.write(Data("App 资源验证失败：\(error)\n".utf8))
        exit(1)
    }
}
// --pack 输入.txt 输出.bin：把解码器的数组算好写成文件（格式见 FlatImage），放进 App 包（scripts/build-app.sh 调用），
// 再映射回来和文本逐条核对。文件名以 bigrams 开头的按二元组打包，词的编号按同一目录里的 words-en.txt。
// .json 按独立中文的表打包（格式见 ChineseTable）。
if let i = CommandLine.arguments.firstIndex(of: "--pack") {
    let args = CommandLine.arguments
    guard i + 2 < args.count else { print("用法：swipecheck --pack 输入.txt|输入.json 输出.bin"); exit(2) }
    let src = URL(fileURLWithPath: args[i + 1]), dst = URL(fileURLWithPath: args[i + 2])
    do {
        let mismatch: Int
        if src.pathExtension == "json" {
            let data = try PackedChinese.pack(json: src)
            mismatch = try PackedChinese.mismatch(data, json: src)
            try data.write(to: dst)
        } else if src.lastPathComponent.hasPrefix("bigrams") {
            let words = try Lexicon.loadEntries(from: src.deletingLastPathComponent().appendingPathComponent("words-en.txt"))
            let rows = try Lexicon.loadBigrams(from: src)
            let built = PathDecoder(entries: words, joiner: " ")
            built.setBigrams(rows)
            guard let image = built.bigramImage else { throw PackedFailure.corrupt }
            try image.data.write(to: dst)
            let mapped = PathDecoder(entries: words, joiner: " ")
            try mapped.setBigrams(image: FlatImage(contentsOf: dst, kind: .bigrams))
            mismatch = try skippedLines(src, rows.count) + bigramMismatch(mapped, rows, words)
        } else {
            let rows = try Lexicon.loadEntries(from: src)
            let joiner = src.lastPathComponent == "words-en.txt" ? " " : ""
            try PathDecoder(entries: rows, joiner: joiner).lexiconImage.data.write(to: dst)
            let mapped = try PathDecoder(image: FlatImage(contentsOf: dst, kind: .lexicon), joiner: joiner)
            mismatch = try skippedLines(src, rows.count) + lexiconMismatch(mapped, rows)
        }
        guard mismatch == 0 else { print("打包后读回来和文本不一样：\(mismatch) 处"); exit(1) }
    } catch {
        FileHandle.standardError.write(Data("打包失败：\(error)\n".utf8))
        exit(1)
    }
    exit(0)
}
// --learn-replay [--pairs] [--context] [--trace 答案] <文件或目录>...
if let i = CommandLine.arguments.firstIndex(of: "--learn-replay") {
    var paths: [String] = []
    var context = false
    var pairs = false
    var trace = Set<String>()
    var args = CommandLine.arguments.dropFirst(i + 1).makeIterator()
    while let arg = args.next() {
        switch arg {
        case "--context": context = true
        case "--pairs": pairs = true
        case "--trace":
            guard let label = args.next(), !label.hasPrefix("--") else {
                print("--trace 后需要一个答案")
                exit(1)
            }
            trace.insert(label.lowercased())
        default:
            guard !arg.hasPrefix("--") else { print("未知选项：\(arg)"); exit(1) }
            paths.append(arg)
        }
    }
    guard !paths.isEmpty, paths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else {
        print("--learn-replay 需要存在的记录文件或目录")
        exit(1)
    }
    exit(try runLearningReplay(paths: paths, context: context, pairs: pairs, trace: trace) ? 0 : 1)
}
// --replay [文件或目录...] / --report out.html [文件或目录...]：用测试平台的真实记录评测。
// 不给路径时读 ~/Library/Application Support/SwipeBoard/sessions/。
if let i = CommandLine.arguments.firstIndex(where: { $0 == "--replay" || $0 == "--report" }) {
    var args = Array(CommandLine.arguments[(i + 1)...])
    // --json 输出文件：把首选、前 3 准确率写成 JSON（perf-check.py 用），这时不跑旧识别器。
    var jsonPath: String?
    if let j = args.firstIndex(of: "--json"), j + 1 < args.count { jsonPath = args[j + 1]; args.remove(at: j + 1) }
    var rest = args.filter { !$0.hasPrefix("--") }
    var report: String?
    if CommandLine.arguments[i] == "--report", !rest.isEmpty { report = rest.removeFirst() }
    if rest.isEmpty {
        rest = [FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeBoard/sessions").path]
    }
    try runReplay(paths: rest, reportPath: report, jsonPath: jsonPath)
    exit(0)
}
if CommandLine.arguments.contains("--decoder") {
    try runDecoderEval(lexiconName: lexiconName)
    exit(0)
}
guard let url = Lexicon.url(named: lexiconName) else { print("找不到 Resources/\(lexiconName).txt"); exit(1) }
let lexicon = try Lexicon.load(from: url)
let t0 = Date()
let recognizer = SwipeRecognizer(lexicon: lexicon)
print("词表 \(lexicon.count) 词，可滑动模板 \(recognizer.wordCount) 个，建模板 \(Int(Date().timeIntervalSince(t0) * 1000)) ms")

func key(_ c: Character, _ layer: Layer = .letters) -> Key {
    KeyboardLayout.keys(for: layer).first { $0.action == .char(c) }!
}
func special(_ a: KeyAction, _ layer: Layer = .letters) -> Key {
    KeyboardLayout.keys(for: layer).first { $0.action == a }!
}
func idealPath(_ w: String) -> [CGPoint] { SwipeRecognizer.keyPath(for: w) }

if CommandLine.arguments.contains("--tune") {
    // 调参用另一组随机种子，评测（种子 42）不参与调参。
    var trng = SeededRandom(seed: 7)
    let ranked = lexicon.map(\.0).filter { SwipeRecognizer.keyPath(for: $0).count >= 2 }
    let groups: [(Double, Range<Int>)] = [(0.5, 0..<1000), (0.3, 1000..<5000), (0.2, 5000..<ranked.count)]
    var cases: [(weight: Double, word: String, feats: [SwipeRecognizer.Features])] = []
    for (w, range) in groups {
        for i in 0..<200 {
            let word = ranked[Int.random(in: range, using: &trng)]
            let noise = i % 2 == 0 ? 0.25 : 0.35
            cases.append((w / 200, word, recognizer.features(SwipeSynth.path(for: word, noise: noise, rng: &trng))))
        }
    }
    var results: [(Double, Double, String)] = []
    for sl in [0.25, 0.35, 0.5, 0.7] {
        for ss in [0.08, 0.12, 0.2] {
            for fw in [0.4, 0.6, 0.9, 1.3] {
                for ew in [3.0, 6.0, 10.0, 16.0] {
                    for mw in [6.0, 15.0] {
                        var p = SwipeRecognizer.Params()
                        p.sigmaLocation = sl; p.sigmaShape = ss; p.freqWeight = fw; p.endWeight = ew; p.missWeight = mw
                        recognizer.params = p
                        var t1 = 0.0, t3 = 0.0
                        for c in cases {
                            let top = c.feats.map { ($0.word, recognizer.score($0)) }.sorted { $0.1 > $1.1 }.prefix(3).map(\.0)
                            if top.first == c.word { t1 += c.weight }
                            if top.contains(c.word) { t3 += c.weight }
                        }
                        results.append((t1, t3, "sigmaLocation \(sl) sigmaShape \(ss) freqWeight \(fw) endWeight \(ew) missWeight \(mw)"))
                    }
                }
            }
        }
    }
    for r in results.sorted(by: { $0.0 + 0.3 * $0.1 > $1.0 + 0.3 * $1.1 }).prefix(8) {
        print(String(format: "top1 %.3f top3 %.3f  ", r.0, r.1) + r.2)
    }
    exit(0)
}

if !evalOnly {
    print("\n[回归检查]")
    checkPackedData()
    try checkPersonalFocus()
    try checkLexiconMigration()
    try checkTypedSymbol()
    try checkResourceFallback()
    try checkPackagedResources()
    try checkPackedChinese()
    try checkInstallBigrams()
    checkLexiconStartupNotices()
    checkFling()
    try checkWordLearning()
    try checkSplitPinyin()
    try checkWordPairLearning()
    print("\n[输入逻辑]")
    let enDecoder = try PathDecoder.load("words-en")!
    do {
        // 下一个词推荐。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.swipe(idealPath("thank"))
        check(c.predictions.isEmpty, "刚滑完一个词：候选栏是替换候选，没有推荐")
        c.tap(special(.space))
        check(c.predictions.contains("you"), "thank 后点空格：推荐里有 you：\(c.predictions)")
        let i = c.predictions.firstIndex(of: "you") ?? 0
        c.pickPrediction(i)
        check(sink.text == "thank you", "点推荐：空格后直接插入：\(sink.text.debugDescription)")
        check(!c.predictions.isEmpty, "点推荐后接着推荐下一个：\(c.predictions)")
        let next = c.predictions[0]
        c.pickPrediction(0)
        check(sink.text == "thank you " + next, "接着点推荐：先补空格：\(sink.text.debugDescription)")
        c.tap(special(.backspace))
        check(sink.text == "thank you ", "推荐的词退格整个删掉（补的空格留着，和滑出来的词一样）：\(sink.text.debugDescription)")
        c.swipe(idealPath("very"))
        check(sink.text == "thank you very" && c.predictions.isEmpty, "推荐出现后照常滑动：补空格、推荐消失：\(sink.text.debugDescription)")
        c.tap(key(",", .symbols))
        check(!c.predictions.isEmpty, "逗号后也推荐：\(c.predictions)")
        c.pickPrediction(0)
        check(sink.text.hasPrefix("thank you very, ") , "逗号后点推荐先补空格：\(sink.text.debugDescription)")
        c.tap(key(".", .letters))
        check(c.predictions.isEmpty, "句号后不推荐（新句子）")
    }
    do {
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.swipe(idealPath("hello"))
        check(sink.text == "hello", "第一次滑动不补空格：\(sink.text.debugDescription)")
        c.swipe(idealPath("world"))
        check(sink.text == "hello world", "连续滑动自动补空格：\(sink.text.debugDescription)")
        let cands = c.candidates
        check(cands.count >= 2, "有多个候选：\(cands)")
        if cands.count >= 2 {
            c.pickCandidate(1)
            check(sink.text == "hello " + cands[1], "点候选词替换刚滑的词：\(sink.text.debugDescription)")
        }
        c.tap(special(.backspace))
        check(sink.text == "hello ", "退格删掉整个滑出的词：\(sink.text.debugDescription)")
        c.tap(special(.backspace))
        check(sink.text == "hello", "之后退格只删一个字：\(sink.text.debugDescription)")
        c.tap(key("s"))
        c.swipe(idealPath("the"))
        check(sink.text == "hellos the", "点了字母后滑动也补空格：\(sink.text.debugDescription)")
        c.tap(special(.space))
        c.swipe(idealPath("new"))
        check(sink.text == "hellos the new", "空格后滑动不重复补空格：\(sink.text.debugDescription)")
        c.tap(key("."))
        check(sink.text == "hellos the new.", "滑完点标点直接贴在词后：\(sink.text.debugDescription)")
    }
    do {
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        let t = Date()
        c.tap(special(.shift), now: t)
        c.swipe(idealPath("hello"))
        check(sink.text == "Hello", "Shift 一次让滑出的词首字母大写：\(sink.text.debugDescription)")
        c.tap(key("a"))
        check(sink.text == "Hello a", "Shift 用过就恢复小写：\(sink.text.debugDescription)")
        c.tap(special(.shift), now: t.addingTimeInterval(10))
        c.tap(special(.shift), now: t.addingTimeInterval(10.2))
        check(c.shift == .locked, "快速按两次 Shift 锁定大写")
        c.tap(special(.space))
        c.swipe(idealPath("world"))
        check(sink.text.hasSuffix(" WORLD"), "锁定时整词大写：\(sink.text.debugDescription)")
        c.tap(special(.toggleLayer))
        check(c.layer == .symbols, "123 切到符号层")
        c.tap(key("1", .symbols))
        check(sink.text.hasSuffix("1"), "符号层输入数字")
        c.tap(special(.enter, .symbols))
        check(sink.text.hasSuffix("\n"), "回车")
        c.tap(special(.globe, .symbols))
        check(c.currentLanguage == "EN", "语言键在只有英文时保持 EN")
    }
    do {
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.swipe(idealPath("whatis"))
        check(sink.text == "what is", "英文一笔滑出两个词：\(sink.text.debugDescription)")
        c.swipe(idealPath("the"))
        check(sink.text == "what is the", "之后再滑照样补空格：\(sink.text.debugDescription)")
        c.tap(special(.backspace))
        check(sink.text == "what is ", "退格删掉刚滑出的词：\(sink.text.debugDescription)")
    }
    do {
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.swipe(idealPath("hello"))
        c.swipe(idealPath("world"))
        c.moveCursor(by: -6)
        check(sink.cursor == 5, "空格键滑动把光标左移 6 格：光标在 \(sink.cursor)")
        c.tap(special(.backspace))
        check(sink.text == "hell world", "移动光标后退格只删一个字：\(sink.text.debugDescription)")
        c.swipe(idealPath("the"))
        check(sink.text == "hellthe world", "移动光标后滑动不自动补空格：\(sink.text.debugDescription)")
        c.moveCursor(by: 100)
        check(sink.cursor == sink.text.count, "光标右移到末尾为止")
    }
    do {
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        for w in ["what", "is", "the", "weather"] { c.swipe(idealPath(w)) }
        check(sink.text == "what is the weather", "准备文字：\(sink.text.debugDescription)")
        c.deleteWords(2)
        check(sink.text == "what is ", "退格往左滑删 2 个词：\(sink.text.debugDescription)")
        check(c.canUndoDelete, "删词后可以撤销")
        c.undoDelete()
        check(sink.text == "what is the weather" && !c.canUndoDelete, "撤销删除恢复原文：\(sink.text.debugDescription)")
        check(c.canRedoDelete, "撤销后可以重做")
        let deleted = sink.text
        c.redoDelete()
        check(sink.text != deleted && c.canUndoDelete && !c.canRedoDelete, "重做再删一次，之后又可以撤销：\(sink.text.debugDescription)")
        c.undoDelete()
        check(sink.text == "what is the weather" && c.canRedoDelete, "重做后再撤销恢复原文：\(sink.text.debugDescription)")
        c.deleteWords(1)
        c.swipe(idealPath("news"))
        check(!c.canUndoDelete, "删词后再输入，就不再显示撤销")
    }
    do {
        // 英文：词后点空格再点句末标点，倒扣空格。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.swipe(idealPath("hello"))
        c.tap(special(.space))
        c.tap(key("."))
        check(sink.text == "hello.", "滑词 + 空格 + 句号：删掉空格，句号贴在词后：\(sink.text.debugDescription)")
        c.swipe(idealPath("world"))
        check(sink.text == "hello. world", "句号后再滑词照样补空格：\(sink.text.debugDescription)")
        c.tap(special(.toggleLayer))
        c.tap(special(.space))
        c.tap(key(",", .symbols))
        check(sink.text == "hello. world,", "从符号层点逗号也倒扣空格：\(sink.text.debugDescription)")
        c.tap(special(.space))
        c.tap(special(.space))
        c.tap(key("?", .symbols))
        check(sink.text == "hello. world,  ?", "连按两次空格后不倒扣（空格前不是词）：\(sink.text.debugDescription)")
        c.tap(special(.toggleLayer))
        c.tap(key("a"))
        c.tap(special(.space))
        c.tap(key("b"))
        check(sink.text.hasSuffix("?a b"), "空格后点字母不受影响：\(sink.text.debugDescription)")
    }
    do {
        // 滑动删词的实时预览：边滑边选中，往回滑缩小，松手才删。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        for w in ["what", "is", "the", "weather"] { c.swipe(idealPath(w)) }
        c.previewDelete(1)
        check(sink.selectedText == "weather" && sink.text == "what is the weather", "滑到 1 个词：选中 weather，还没删")
        c.previewDelete(3)
        check(sink.selectedText == "is the weather", "滑到 3 个词：选中 “is the weather”：\(sink.selectedText.debugDescription)")
        c.previewDelete(2)
        check(sink.selectedText == "the weather", "往回滑到 2 个词：选区缩小为 “the weather”：\(sink.selectedText.debugDescription)")
        c.commitDelete()
        check(sink.text == "what is " && c.canUndoDelete, "松手删掉选中的 2 个词：\(sink.text.debugDescription)")
        c.undoDelete()
        check(sink.text == "what is the weather", "撤销恢复：\(sink.text.debugDescription)")
        c.previewDelete(2)
        c.previewDelete(0)
        c.commitDelete()
        check(sink.text == "what is the weather" && sink.selStart == nil && !c.canUndoDelete, "滑回 0 再松手：什么都不删")
    }
    do {
        // 往回选超过了文本开头，再往回滑：选区要和显示的词数一致，不能缩过头。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        for w in ["red", "blue"] { c.swipe(idealPath(w)) }
        c.previewDelete(5)
        check(sink.selectedText == "red blue", "滑到 5 个词（只有 2 个）：全选：\(sink.selectedText.debugDescription)")
        c.previewDelete(2)
        check(sink.selectedText == "red blue", "往回滑到 2 个词：仍选中 2 个词：\(sink.selectedText.debugDescription)")
        c.previewDelete(1)
        check(sink.selectedText == "blue", "往回滑到 1 个词：选中 blue：\(sink.selectedText.debugDescription)")
        c.commitDelete()
        check(sink.text == "red ", "松手删掉 blue：\(sink.text.debugDescription)")
    }
    do {
        // 文本框是空的（App 读到的选区是空字符串）：松手不发删除，也不提供撤销
        // （撤销会让目标 App 撤掉它自己的上一步，比如把刚发送后清空的输入框恢复回来）。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.previewDelete(2)
        c.commitDelete(selectionEmpty: true)
        check(sink.text == "" && !c.canUndoDelete && c.pendingDeleteCount == 0, "空文本框滑动删词：不删、不提供撤销")
        c.undoDelete()
        check(sink.text == "", "空文本框：撤销什么都不做：\(sink.text.debugDescription)")
    }
    do {
        // 滑动途中焦点换了 App：松手不删。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        for w in ["red", "blue"] { c.swipe(idealPath(w)) }
        c.previewDelete(1)
        c.commitDelete(sameTarget: false)
        check(sink.text == "red blue" && !c.canUndoDelete && c.pendingDeleteCount == 0, "焦点换了 App：松手不删：\(sink.text.debugDescription)")
        // 键盘在滑动途中被收起：待删计数清零。
        c.previewDelete(1)
        c.reset()
        check(c.pendingDeleteCount == 0, "收起键盘清掉待删计数")
    }
    do {
        // 在键盘外点过鼠标（可能换了文本框）：不再倒扣空格，也不再提供撤销删除。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.swipe(idealPath("hello"))
        c.tap(special(.space))
        c.breakContext()
        c.tap(key("."))
        check(sink.text == "hello .", "空格后在键盘外点过鼠标，句号不倒扣空格：\(sink.text.debugDescription)")
        c.deleteWords(1)
        c.breakContext()
        check(!c.canUndoDelete, "删词后在键盘外点过鼠标，不再提供撤销删除")
    }
    do {
        // 日常记录的隐式标注：从操作推断每一笔的答案。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        let labeler = ImplicitLabeler()
        var got: [(String, String)] = []
        labeler.onLabeled = { got.append(($0.label, $0.source.rawValue)) }
        c.onEvent = { labeler.handle($0) }
        func swipe(_ w: String) { c.swipe(idealPath(w)) }
        swipe("hello"); c.tap(special(.space))
        check(got.map(\.0) == ["hello"] && got.last?.1 == "accepted", "滑完打空格：首选被接受：\(got)")
        got = []
        swipe("world"); swipe("again")
        check(got.map(\.0) == ["world"], "接着滑下一笔：上一笔被接受，最新一笔还没定：\(got)")
        got = []
        c.tap(special(.space))
        swipe("hello"); c.pickCandidate(1); let picked = c.candidates[1]; c.tap(key("."))
        check(got.count == 2 && got[1] == (picked, "picked"), "点了候选：答案是点的那个：\(got)")
        got = []
        swipe("hello"); c.tap(special(.backspace)); swipe("world"); c.tap(special(.space))
        check(got.map(\.0) == ["world", "world"] && got.map(\.1) == ["accepted", "reswiped"], "退格删掉重滑：被删的那笔答案是重滑的词：\(got)")
        got = []
        swipe("hello"); c.tap(special(.backspace)); for ch in "help" { c.tap(key(ch)) }; c.tap(special(.space))
        check(got.count == 1 && got[0] == ("help", "typed"), "退格删掉手打：答案是手打的词：\(got)")
        got = []
        swipe("hello"); c.moveCursor(by: -2); c.tap(special(.space))
        check(got.isEmpty, "滑完移动光标：前后关系不可靠，丢弃：\(got)")
        swipe("hello"); c.breakContext(); c.tap(special(.space))
        check(got.isEmpty, "滑完在键盘外点鼠标：丢弃：\(got)")
        swipe("hello"); c.tap(special(.backspace)); c.tap(special(.backspace)); swipe("world"); c.tap(special(.space))
        check(got.map(\.0) == ["world"], "删掉之后又往前删：被删的那笔丢弃，只留重滑的：\(got)")
    }
    if let zhURL = Lexicon.url(named: "pinyin-zh"), let zh = try? Lexicon.loadEntries(from: zhURL) {
        let sink = RecordingSink()
        let zhLang = Language(label: "中", kind: .pinyin,
                              recognizer: PathDecoder(entries: zh.map { ($0.word, $0.count, $0.hint) }, joiner: ""))
        let c = InputController(sink: sink, languages: [Language(label: "EN", kind: .english, recognizer: enDecoder), zhLang])
        var switched: String?
        c.onLanguageChange = { switched = $0.label }
        c.swipe(idealPath("hello"))
        c.tap(special(.globe))
        check(c.currentLanguage == "中" && switched == "中", "语言键切到中文并通知 App")
        check(c.candidates.isEmpty, "切换语言清空候选")
        c.swipe(idealPath("women"))
        c.swipe(idealPath("xianzai"))
        check(sink.text == "hellowomenxianzai", "拼音连续滑动不补空格：\(sink.text.debugDescription)")
        check(c.hint(at: 0)?.hasPrefix("现在") == true, "拼音候选带汉字提示：\(c.hint(at: 0) ?? "-")")
        c.swipe(idealPath("wode"))
        check(sink.text.hasSuffix("xianzaiwode") && c.label(at: 0) == "wo de" && c.hint(at: 0) == "我的",
              "一笔滑出两个拼音单元 wo de（我的）：\(c.label(at: 0)) \(c.hint(at: 0) ?? "-")")
        c.tap(special(.backspace))
        check(sink.text == "hellowomenxianzai", "拼音模式退格删掉整个滑出的拼音：\(sink.text.debugDescription)")
        c.tap(special(.shift))
        c.swipe(idealPath("dianying"))
        check(sink.text == "hellowomenxianzaidianying", "拼音不跟 Shift 大写：\(sink.text.debugDescription)")
        c.breakContext()
        c.tap(special(.backspace))
        check(sink.text == "hellowomenxianzaidianyin", "在键盘外点过鼠标后，退格只删一个字：\(sink.text.debugDescription)")
        c.tap(special(.globe))
        check(c.currentLanguage == "EN", "再按一次回到英文")
    } else {
        check(false, "找不到拼音词表 Resources/pinyin-zh.txt")
    }
    do {
        // 坐标落在键之间或边缘时的命中。
        check(KeyboardLayout.key(at: CGPoint(x: 0.5, y: 0.5), layer: .letters)?.label == "q", "命中 q")
        check(KeyboardLayout.key(at: CGPoint(x: 9.9, y: 2.5), layer: .letters)?.action == .backspace, "命中退格")
        check(KeyboardLayout.key(at: CGPoint(x: 0.2, y: 1.5), layer: .letters)?.label == "a", "a 行左侧空隙归到 a")
    }
    do {
        // 后台识别：识别期间的操作排队，结果回来后按原顺序执行，最终和同步识别一样；点候选针对旧候选，忽略。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        var jobs: [() -> Void] = []
        c.runRecognition = { work, done in jobs.append { done(work()) } }
        func finish() { if !jobs.isEmpty { jobs.removeFirst()() } }
        var events: [String] = []
        c.onEvent = { e in
            switch e {
            case let .stroke(_, _, _, _, committed): events.append("stroke:\(committed ?? "-")")
            case let .tap(key, _, _): events.append("tap:\(key)")
            case let .pick(i, _): events.append("pick:\(i)")
            default: events.append("other")
            }
        }
        c.swipe(idealPath("hello"))
        c.tap(special(.space))
        c.tap(special(.shift))
        c.swipe(idealPath("world"))
        c.pickCandidate(1)
        c.tap(key("."))
        check(sink.text == "" && c.isRecognizing && events.isEmpty, "后台识别期间不出字，之后的操作排队：\(sink.text.debugDescription) \(events)")
        var idle = false
        c.whenIdle { idle = true }
        finish()
        check(sink.text == "hello " && c.isRecognizing && !idle, "第一笔结果回来：出字、执行排队的空格，再开始识别第二笔：\(sink.text.debugDescription)")
        finish()
        check(sink.text == "hello World." && !c.isRecognizing && idle, "第二笔回来后执行剩下的操作，结果和同步识别一样：\(sink.text.debugDescription)")
        check(events == ["stroke:hello", "tap:space", "tap:⇧", "stroke:World", "tap:."], "事件按原顺序记录，识别中点的候选被忽略：\(events)")
        c.swipe(idealPath("the"))
        c.reset()
        c.tap(key("a"))
        finish()
        check(sink.text == "hello World. thea", "识别中收起：先出字再收起，收起后不补空格：\(sink.text.debugDescription)")
    }
    do {
        // 识别中在键盘外点了鼠标（焦点可能换了）：这一笔和排在后面的操作丢掉，迟到的结果也不出字。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        var jobs: [() -> Void] = []
        c.runRecognition = { work, done in jobs.append { done(work()) } }
        c.swipe(idealPath("hello"))
        c.tap(special(.space))
        c.breakContext()
        check(!c.isRecognizing, "识别中点了键盘外：不再等这一笔")
        for j in jobs { j() }
        check(sink.text == "", "识别中点了键盘外：迟到的结果和排队的空格都不打出去：\(sink.text.debugDescription)")
        c.tap(key("a"))
        check(sink.text == "a", "之后照常输入：\(sink.text.debugDescription)")
    }
    do {
        // 暂停队列（App 切换系统输入法期间）：按键排队，恢复后按顺序发出。
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: enDecoder)
        c.suspendQueue()
        c.tap(key("a"))
        c.tap(key("b"))
        check(sink.text == "", "队列暂停时按键排队：\(sink.text.debugDescription)")
        c.resumeQueue()
        check(sink.text == "ab", "恢复后按顺序发出：\(sink.text.debugDescription)")
    }
}

print("\n[识别准确率：合成轨迹]")
print("说明：轨迹由程序生成（键心加噪声、段间弯曲），比真人轨迹规整，只能作为回归基准。")
let ranked = lexicon.map(\.0).filter { SwipeRecognizer.keyPath(for: $0).count >= 2 }
var rng = SeededRandom(seed: 42)
let sets: [(String, [String])] = [
    ("前 1000 常用词", (0..<300).map { _ in ranked[Int.random(in: 0..<1000, using: &rng)] }),
    ("1000–5000 名", (0..<300).map { _ in ranked[Int.random(in: 1000..<5000, using: &rng)] }),
    ("5000 名以后", (0..<300).map { _ in ranked[Int.random(in: 5000..<ranked.count, using: &rng)] }),
]
for noise in [0.15, 0.25, 0.35] {
    for (name, words) in sets {
        var top1 = 0, top3 = 0
        var misses: [String] = []
        let start = Date()
        for w in words {
            let path = SwipeSynth.path(for: w, noise: noise, rng: &rng)
            let r = recognizer.recognize(path).map(\.word)
            if r.first == w { top1 += 1 } else if misses.count < 4 { misses.append("\(w)→\(r.first ?? "-")") }
            if r.contains(w) { top3 += 1 }
        }
        let ms = Date().timeIntervalSince(start) * 1000 / Double(words.count)
        print(String(format: "  噪声 %.2f  %@  top1 %3d%%  top3 %3d%%  每次 %.1f ms  例：%@",
                     noise, name.padding(toLength: 14, withPad: " ", startingAt: 0),
                     top1 * 100 / words.count, top3 * 100 / words.count, ms, misses.joined(separator: " ")))
    }
}

if !evalOnly { print(failures == 0 ? "\n输入逻辑检查全部通过" : "\n输入逻辑检查失败 \(failures) 项") }
exit(failures == 0 ? 0 : 1)
