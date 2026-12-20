import AppKit
import SwipeCore

extension AppLogicChecks {
    static func checkIndependentChinese() {
        do {
            let engine = try DirectChinese.load()
            let decoder = PathDecoder(entries: try Lexicon.loadEntries(named: "pinyin-zh"), joiner: "")
            let zh = Language(label: "中", kind: .pinyin, recognizer: decoder)
            let en = Language(label: "EN", kind: .english, recognizer: decoder)
            let sink = Snapshot.RecordingTextSink()
            let c = InputController(sink: sink, languages: [zh, en])
            let v = KeyboardView(controller: c)
            v.frame = CGRect(x: 0, y: 0, width: 780, height: KeyboardView.height(forWidth: 780).rounded())
            let keys = KeyboardLayout.keys(for: .letters)
            func key(_ action: KeyAction) -> Key { keys.first { $0.action == action }! }
            func tap(_ action: KeyAction) { c.tap(key(action)) }
            func type(_ s: String) { for ch in s { tap(.char(ch)) } }
            func reset() { c.breakContext(); sink.reset() }
            func swipe(_ py: String) { v.simulateSwipe(units: SwipeRecognizer.keyPath(for: py)) }

            swipe("zhoumo")
            check(!c.usingDirectChinese && sink.text == "zhoumo", "默认仍把滑出的拼音发送给系统")
            reset()
            c.setDirectChinese(engine)
            c.wordLearningIsSecure = { false }
            var systemPicks = 0
            v.systemCandidates = ["旧候选"]
            v.onPickSystem = { _ in systemPicks += 1 }
            swipe("zhoumo")
            check(c.candidates.first == "周末" && sink.text.isEmpty && c.predictions.isEmpty, "直选待选不发拼音、不提前联想")
            v.tapCandidateForBench(0)
            check(sink.text == "周末" && c.predictions.first == "综艺", "点选周末，首推综艺")
            v.tapCandidateForBench(0)
            v.tapCandidateForBench(0)
            check(sink.text == "周末综艺推荐" && systemPicks == 0, "联想可以连点，不点系统旧候选")
            tap(.backspace)
            check(sink.text == "周末综艺" && c.predictions.first == "推荐", "退回联想恢复前文")
            swipe("shipin")
            check(c.predictions.isEmpty && !c.candidates.isEmpty, "直接续划时选字优先")
            reset()
            swipe("shipin")
            check(c.candidates == ["视频","食品","饰品"], "双词典前三包含三种 shipin")
            for (i, pair) in [("视频","剪辑"), ("食品","安全"), ("饰品","搭配")].enumerated() {
                v.tapCandidateForBench(i)
                check(sink.text == pair.0 && c.predictions.first == pair.1, "按实际选字联想 " + pair.0)
                tap(.backspace)
                check(sink.text.isEmpty && !c.candidates.isEmpty, "退格改选 " + pair.0)
            }
            swipe("anquan")
            check(c.candidates.first == "食品安全" && sink.text.isEmpty, "连划后整组待选")
            tap(.backspace)
            check(c.chineseSpelling == "shipin", "待选退格仅退最后一笔")
            c.turnChinesePage(1)
            check(c.chinesePage == 1 && !c.candidates.isEmpty, "同音候选可翻页")
            c.turnChinesePage(-1)
            tap(.char("2"))
            check(sink.text == "食品", "数字选字")
            reset()
            swipe("zhoumo")
            swipe("zongyi")
            check(c.candidates.first == "周末综艺", "连划两笔合选周末综艺")
            reset()
            swipe("kuaidi")
            let space = key(.space).center
            v.beginForBench(units: [space]); v.endForBench(unit: space)
            check(sink.text == "快递" && systemPicks == 0, "点拼音后空格确认汉字")
            check(c.predictions.contains("单号") == engine.hasQQ, "可选 QQ 表与快递联想一致")
            if engine.hasQQ {
                c.pickPrediction(1)
                check(sink.text == "快递单号" && c.predictions.contains("查询"), "QQ 词表接单号、查询")
            }
            reset()
            type("shipin")
            check(c.candidates.first == "视频", "点拼音也能选字")
            v.beginForBench(units: [space]); c.breakContext(); v.endForBench(unit: space)
            check(sink.text.isEmpty && c.candidates.isEmpty, "空格按下后焦点变化不再发键")
            type("zhoumo")
            check(c.candidates.first == "周末", "安全检查前已有候选")
            c.directBlocked = { true }
            c.pickCandidate(0)
            check(sink.text.isEmpty && c.candidates.isEmpty, "安全输入撤下待选")
            c.directBlocked = { false }
            var deliver: (() -> Void)?
            c.runRecognition = { work, done in deliver = { done(work()) } }
            swipe("shipin")
            tap(.space)
            c.invalidateWordLearningContext()
            deliver?()
            check(sink.text.isEmpty && !c.isRecognizing && c.candidates.isEmpty, "焦点变化丢弃迟到的识别和排队空格")
            c.runRecognition = nil
            type("zhoumo")
            tap(.space)
            c.moveCursor(by: -1)
            check(c.predictions.isEmpty && c.learnedWordCount == 0, "光标移动清联想，独立中文不写个人词库")
            reset()
            type("shi")
            c.setDirectChinese(nil)
            check(c.candidates.isEmpty && sink.text.isEmpty, "切回系统不提交残留待选")
            type("ni")
            check(sink.text == "ni", "关闭后回到拼音按键路径")
            let onlyEN = InputController(sink: sink, languages: [en])
            onlyEN.setDirectChinese(engine, fallback: zh)
            onlyEN.selectLanguage(1)
            check(onlyEN.usingDirectChinese, "没启用系统拼音也能切到独立中文")
            onlyEN.setDirectChinese(nil)
            check(onlyEN.language.kind == .english && onlyEN.languages.count == 1, "关闭后恢复原语言列表")
        } catch {
            check(false, "独立中文词典加载失败 \(error)")
        }
    }
}
