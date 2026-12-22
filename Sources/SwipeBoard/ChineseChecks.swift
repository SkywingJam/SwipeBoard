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
            check(c.candidates.count == 8 && c.candidates.prefix(3) == ["视频","食品","饰品"], "双词典前三包含三种 shipin")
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
            check(c.predictions.prefix(3).contains("单号") == engine.hasQQ, "可选 QQ 表与快递联想一致")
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
            reset()
            v.systemCandidates = []
            c.onChange = { [weak v] in v?.needsDisplay = true }
            func click(_ r: CGRect) {
                let p = CGPoint(x: r.midX, y: r.midY)
                v.begin(at: p); v.end(at: p)
            }
            var dictations = 0
            v.onDictation = { dictations += 1 }
            for large in [false, true] {
                v.bigScreen.enabled = large
                v.bigScreen.fontScale = large ? 1.3 : 1
                let words = engine.prediction.predict("周末综艺")
                check((8...24).contains(words.count) && words.first == "推荐", "周末综艺保留首选，联想最多 24 项")
                for target in words.indices {
                    reset()
                    c.showSystemPredictions("周末综艺", using: engine.prediction)
                    let row = v.suggestionRow()
                    let cells = row.items.map(\.rect)
                    var valid = !v.expanded && !cells.isEmpty && cells.allSatisfy {
                        abs($0.midY - v.micRect.midY) < 0.01 && abs($0.midY - v.undoRect.midY) < 0.01 && $0.width > 0
                    } && zip(cells, cells.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 0.01 }
                    if !cells.indices.contains(target) {
                        click(v.micRect)
                        valid = valid && v.expanded && sink.text.isEmpty && c.predictions == words
                        if !v.choiceLayout.indices.contains(target) { click(v.panelPager(1)) }
                    }
                    v.tapCandidateForBench(target)
                    check(valid && sink.text == words[target] && !v.expanded, "单排联想点选第 \(target+1) 项，大屏 \(large)")
                }
            }
            v.bigScreen.enabled = false
            for (i, mark) in InputController.chinesePunctuation.enumerated() {
                reset()
                c.showSystemPredictions("墨尔本", using: engine.prediction)
                let row = v.suggestionRow()
                let valid = row.items.map(\.word) == ["天气"] + InputController.chinesePunctuation
                v.tapCandidateForBench(i + 1)
                check(valid && sink.text == mark && !c.hasConfirmedChinese && c.predictions.isEmpty, "联想不足时直接点标点 " + mark)
            }
            reset()
            c.showSystemPredictions("周末", using: engine.prediction)
            click(v.micRect)
            click(v.micRect)
            check(!v.expanded && c.predictions.count >= 8 && sink.text.isEmpty, "收起不打断联想")
            click(v.micRect)
            click(v.punctuationCell(5))
            check(sink.text == "……" && !v.expanded && !c.hasConfirmedChinese, "展开后点省略号并收起")
            reset()
            c.showSystemPredictions("周末", using: engine.prediction)
            reset()
            check(!c.hasConfirmedChinese && c.predictions.isEmpty, "点击键盘外清除已确认中文上下文")
            c.showSystemPredictions("晞昀", using: engine.prediction)
            check(c.predictions.isEmpty && v.suggestionRow().items.map(\.word) == InputController.chinesePunctuation,
                  "已确认但没有联想时只补标点")
            c.directBlocked = { true }
            v.tapCandidateForBench(0)
            check(sink.text.isEmpty && !c.hasConfirmedChinese, "安全输入拦住标点并撤回上下文")
            c.directBlocked = { false }
            reset()
            swipe("nihao")
            click(v.micRect)
            let spelling = sink.text
            check(v.expanded && v.choiceLayout.count == c.candidates.count, "系统尚未返回汉字时可展开拼音候选")
            click(v.micRect)
            check(!v.expanded && sink.text == spelling && !c.candidates.isEmpty, "收起保留待选拼音")
            reset()
            var selected = -1
            v.onPickSystem = { selected = $0 }
            v.systemCandidates = (1...13).map { "选项" + String($0) }
            click(v.micRect)
            check(v.expanded && v.choiceLayout.indices.count == 13 && v.choiceLayout.cell(12).midY > v.bounds.height * 0.8,
                  "系统候选占满键盘，末行覆盖原空格键区域")
            var starts = 0
            v.onStartInput = { starts += 1 }
            let from = v.choiceLayout.cell(0)
            let to = v.choiceLayout.cell(12)
            v.begin(at: CGPoint(x: from.midX, y: from.midY))
            v.move(to: CGPoint(x: to.midX, y: to.midY))
            v.end(at: CGPoint(x: to.midX, y: to.midY))
            check(v.expanded && selected == -1 && sink.text.isEmpty && starts == 0, "展开后跨格拖动不选词、不滑出拼音")
            v.tapCandidateForBench(12)
            check(selected == 12 && !v.expanded && sink.text.isEmpty && starts == 0, "点面板底部只选原生第十三项，不触发按键")
            v.systemCandidates = (1...45).map { "字" + String($0) }
            click(v.micRect)
            click(v.panelPager(1))
            v.tapCandidateForBench(44)
            check(selected == 44 && !v.expanded && sink.text.isEmpty, "系统候选翻页按原序号选字")
            click(v.micRect)
            let cell = v.choiceLayout.cell(8)
            let down = CGPoint(x: cell.midX, y: cell.midY)
            v.begin(at: down)
            v.systemCandidates = ["换了"]
            v.end(at: down)
            check(selected == 44 && !v.expanded && sink.text.isEmpty && starts == 0, "按住面板时列表刷新不选新字或误发按键")
            v.onStartInput = nil
            let right = CGPoint(x: v.micRect.midX, y: v.micRect.midY)
            v.begin(at: right)
            v.systemCandidates = []
            v.end(at: right)
            check(dictations == 0, "按下后候选消失不误开听写")
            click(v.micRect)
            check(dictations == 1, "无候选恢复麦克风（模拟回调）")
            reset()
            // 离屏逐帧检查。模拟系统先作废旧按钮，稍后才回传新候选。
            do {
                let sys = SystemCandidates()
                sys.onSettled = { [weak v] in v?.finishSystemBarUpdate() }
                c.onClearSystemCandidates = { sys.clear() }
                v.onStartInput = { [weak v] in v?.holdSystemBar(); v?.systemCandidates = [] }
                var picked = 0
                v.onPickSystem = { [weak v] _ in
                    picked += 1
                    v?.holdSystemBar()
                    v?.systemCandidates = []
                }
                func image() -> CGImage {
                    v.commitForBench()
                    let top = v.subviews.compactMap { $0 as? PaintView }.first { $0.name == "顶层" }!
                    return top.layer!.contents as! CGImage
                }
                func unchanged(_ previous: CGImage) -> Bool { PaintView.diffPixels(previous, image()) == 0 }
                let h = key(.char("h")).center
                v.systemCandidates = ["字", "最"]
                let first = image()
                v.beginForBench(units: [h])
                check(v.systemCandidates.isEmpty && unchanged(first), "按下字母立即作废系统候选，顶栏逐像素不变")
                v.endForBench(unit: h)
                v.markAllDirtyForBench()
                check(unchanged(first), "等系统拼音期间重绘也不露出空栏或麦克风")
                click(v.micRect)
                v.tapCandidateForBench(0)
                check(!v.expanded && dictations == 1 && picked == 0 && sink.text == "h", "旧候选与展开按钮不可点击")
                v.systemCandidates = ["中", "这"]
                sys.onSettled?()
                check(!unchanged(first), "收到新汉字后替换顶栏")
                reset()
                swipe("zhoumo")
                v.systemCandidates = ["周末"]
                sys.onSettled?()
                let han = image()
                let space = key(.space).center
                v.beginForBench(units: [space]); v.endForBench(unit: space)
                check(picked == 1 && unchanged(han), "空格选字期间不把次行拼音移到主行")
                c.systemCandidateSelection()("周末")
                check(unchanged(han), "确认已选汉字时不闪空栏")
                c.showSystemPredictions("周末", using: engine.prediction)
                sys.onSettled?()
                check(!unchanged(han) && c.predictions.first == "综艺", "最终确认后直接从汉字换到联想")
                let next = image()
                swipe("nihao")
                check(!c.candidates.isEmpty && unchanged(next), "联想接着滑，拼音备选不抢主行")
                c.invalidateWordLearningContext()
                check(!unchanged(next), "换焦点立即撤掉暂留的联想画面")
                reset()
                v.systemCandidates = ["周末"]
                let prior = image()
                click(v.micRect)
                _ = image()
                v.tapCandidateForBench(0)
                check(!v.expanded && unchanged(prior), "展开选字后暂留收起的一行，不留面板标题")
                sys.onSettled?()
                check(!unchanged(prior), "系统最终无候选即清空")
                reset()
                v.systemCandidates = ["你", "拟"]
                let priorToSwipe = image()
                swipe("zhoumo")
                let beforeSpace = sink.text
                v.beginForBench(units: [space])
                let steady = unchanged(priorToSwipe)
                v.endForBench(unit: space)
                check(steady && unchanged(priorToSwipe) && sink.text == beforeSpace + " " && picked == 2,
                      "新字还没返回就按空格，不闪拼音、不选旧字，照常发空格")
                sys.onSettled?()
                v.onStartInput = nil
                c.onClearSystemCandidates = nil
                v.onPickSystem = nil
                reset()
            }
            let focus = FocusSecureTracker()
            focus.keyboardVisible = { true }
            focus.frontPID = { 42 }
            focus.selfPID = 1
            focus.onInvalidate = { c.invalidateWordLearningContext(sameField: $0) }
            var secure = false
            focus.query = { _, done in done(secure) }
            c.showSystemPredictions("周末", using: engine.prediction)
            focus.refresh(.focusChange, sameField: true)
            check(c.predictions.first == "综艺", "原生拼音确认后，同一输入框的重复通知保留联想")
            v.tapCandidateForBench(0)
            v.tapCandidateForBench(0)
            check(sink.text == "综艺推荐", "系统已上屏周末，连续选联想不重复上屏、不补空格")
            tap(.backspace)
            check(sink.text == "综艺" && c.predictions.first == "推荐", "原生联想退回一步")
            swipe("shipin")
            check(sink.text == "综艺shipin" && c.predictions.isEmpty, "原生续滑仍发拼音，不插空格")
            reset()
            c.showSystemPredictions("食品", using: engine.prediction)
            check(c.predictions.first == "安全", "原生按已确认的食品推荐")
            focus.refresh(.focusChange)
            check(c.predictions.isEmpty, "原生换焦点撤回联想")
            c.setDirectChinese(engine)
            swipe("zhoumo")
            tap(.space)
            focus.refresh(.focusChange, sameField: true)
            check(c.predictions.first == "综艺", "独立中文重复焦点通知不清空联想")
            secure = true
            focus.refresh(.focusChange, sameField: true)
            check(c.predictions.isEmpty, "同一输入框变为安全输入时撤回联想")
            for (py, suffix, target) in [("wancheng", "l", "完成了"), ("zhidao", "l", "知道了"),
                                         ("jintian", "tq", "今天天气"), ("keyi", "m", "可以吗")] {
                reset()
                swipe(py)
                type(suffix)
                check(c.candidates.first == target && sink.text.isEmpty, "滑 " + py + " 点 " + suffix + " 首选 " + target)
                tap(.space)
                check(sink.text == target, "混拼空格上屏 " + target)
            }
            for py in ["wanchengle", "wanchengl", "zhidaol"] {
                reset(); type(py)
                check(c.candidates.first == (py.hasPrefix("wan") ? "完成了" : "知道了"), "点按混拼 " + py)
            }
            reset()
            c.runRecognition = { work, done in deliver = { done(work()) } }
            swipe("wancheng")
            type("l")
            deliver?()
            c.runRecognition = nil
            check(c.candidates.first == "完成了", "识别尚未结束时点 l 也能补全")
            tap(.backspace)
            check(c.candidates.first == "完成", "退格只撤掉简拼")
            type("vvv")
            check(c.candidates.first == "完成" && c.chinesePartial, "后段暂时无法解析时仍可选择前段")
            tap(.space)
            check(sink.text == "完成" && c.chineseSpelling == "vvv" && c.predictions.isEmpty, "选前段时保留未选完的拼音")
            c.pickChinesePunctuation(0)
            check(sink.text == "完成" && c.chineseSpelling == "vvv", "拼音未选完不能插入补位标点")
            reset(); type("shi")
            click(v.micRect)
            let all = c.allChineseChoices
            check(v.expanded && all.count > 8 && v.choiceLayout.count == all.count, "独立中文面板列出八项以外的同音字")
            if all.count > 8 {
                let last = all.count - 1
                if !v.choiceLayout.indices.contains(last) { click(v.panelPager(1)) }
                v.tapCandidateForBench(last)
                check(!v.expanded && sink.text == all[last], "独立中文面板末项上屏")
                tap(.backspace)
                check(sink.text.isEmpty && c.chinesePage == last / 8 && c.candidates.contains(all[last]), "退格恢复所选汉字所在页")
            }
            for i in 0..<8 {
                reset(); type("shi")
                let word = c.candidates.indices.contains(i) ? c.candidates[i] : ""
                v.tapCandidateForBench(i)
                check(!word.isEmpty && sink.text == word, "独立中文点选第 " + String(i+1) + " 格")
            }
            reset(); type("shi"); tap(.char("8"))
            check(sink.text == "石", "第八格支持数字选词")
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
