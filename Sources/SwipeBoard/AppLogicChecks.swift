import AppKit
import SwipeCore

/// `SwipeBoard --check-logic`：App 这一层的无界面逻辑检查（不显示窗口，不发按键，不读写设置）。
/// 输出格式和 swipecheck 一样（"  ok" / "  FAIL"），scripts/perf-check.py 一起计数。返回失败数。
///
/// - 滑动删词中收起键盘（2026-11-29 代码审核 P1）：同一 App 里收起、切到别的 App 后收起、重开后在另一个 App 删词。
/// - 跟着输入框的自动弹出（用户要求，2026-11-29）：主动隐藏后不弹、贴边小图标照样弹并回到小图标。
/// - 移动键盘中收起（审核 P2）：KeyboardPanel 的拖动状态、松手轮询、移动监听、排队的甩出判断都要清掉，旧回调不起作用。
/// - 滑动轨迹的彗星尾（TrailChecks.swift）：收尖、时间窗、松手后消失并停掉定时器、按着不动只剩圆头、自交不出空洞。
/// - 触控板设备恢复（TrackpadChecks.swift，2026-12-03 审查）：设备暂时没进列表、冷启动启动失败、真断开、连续通知、重取时的迟到触点。
/// - 少发跨进程辅助功能调用（FocusChecks.swift，2026-12-12）：焦点元素批量读、按需读光标，结果和以前的读法一样；
///   密码框判断键盘隐藏时不读，显示着的每一刻和以前每次都读的结果一样。
/// - 实时首选限频（LivePreviewThrottle，2026-12-12）：停手补算、两次识别的间隔、松手后不再识别、出字不变、关掉实时首选不识别。
/// - 实时首选的省算搜索（PathDecoder.recognizeTop，2026-12-24）：滑动途中每一处的首选和完整识别相同，CPU 至少省三成。
enum AppLogicChecks {
    private static var failures = 0

    static func check(_ cond: Bool, _ msg: String) {
        if cond { print("  ok   \(msg)") } else { print("  FAIL \(msg)"); failures += 1 }
    }

    static func run() -> Int32 {
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)
        print("App 逻辑检查")
        checkPinyinSpace()
        checkIndependentChinese()
        checkChineseRanking()
        checkChineseMemory()
        checkDeleteCancel()
        checkMoveCancel()
        checkVisibility()
        checkTrail()
        checkTrackpad()
        checkFocusReading()
        checkLivePreviewThrottle()
        checkLivePreviewSearch()
        print(failures == 0 ? "全部通过" : "\(failures) 项失败")
        return failures == 0 ? 0 : 1
    }

    /// 不识别：这里只测删词、移动，用不到识别结果。
    private final class NoRecognizer: StrokeRecognizer {
        func recognize(_ points: [CGPoint], limit: Int, context: String?, times: [Double]?) -> [SwipeCandidate] { [] }
    }

    /// 记下每个按键发给了哪个 App（假的前台 App）。
    private final class Sink: TextSink {
        var front: () -> String = { "?" }
        var ops: [String] = []
        private func log(_ s: String) { ops.append("\(front()):\(s)") }
        func insert(_ text: String) { log("insert(\(text))") }
        func deleteBackward(_ count: Int) { log("deleteBackward(\(count))") }
        func pressReturn() { log("return") }
        func moveCursor(by steps: Int) { log("moveCursor(\(steps))") }
        func deleteWords(_ count: Int) { log("deleteWords(\(count))") }
        func extendSelectionByWords(_ delta: Int) { log("extend(\(delta))") }
        func collapseSelection() { log("collapse") }
        func deleteSelection() { log("deleteSelection") }
        func undo() { log("undo") }
        func redo() { log("redo") }
    }

    private static func checkPinyinSpace() {
        let sink = Sink()
        let zh = Language(label: "中", kind: .pinyin, recognizer: NoRecognizer())
        let view = KeyboardView(controller: InputController(sink: sink, languages: [zh]))
        view.frame = CGRect(x: 0, y: 0, width: 600, height: KeyboardView.height(forWidth: 600).rounded())
        let keys = KeyboardLayout.keys(for: .letters)
        let space = keys.first { $0.action == .space }!.center
        var picks: [Int] = []
        view.onPickSystem = { picks.append($0) }
        func press() { view.beginForBench(units: [space]) }
        func release() { view.endForBench(unit: space) }
        view.systemCandidates = ["周末综艺", "周末"]
        view.bigScreen.enabled = true
        check(view.spaceHint == nil, "大屏模式默认不在空格键上显示首选")
        view.bigScreen.spaceHint = true
        check(view.spaceHint == "周末综艺", "打开远看提示后空格键显示首选")
        view.bigScreen.enabled = false
        check(view.spaceHint == nil && view.bigScreen.spaceHint, "普通模式隐藏首选提示，保留大屏偏好")
        press(); release()
        check(picks == [0] && sink.ops.isEmpty, "空格点一次只选一次系统首选，不发按键")
        picks = []; sink.ops = []
        press(); view.systemCandidates = []; release()
        view.systemCandidates = ["周末"]
        press(); view.systemCandidates = ["周末综艺"]; release()
        check(picks.isEmpty && sink.ops.isEmpty, "按住时系统首选消失或换字，松手不选也不发空格")
        sink.ops = []
        press()
        view.moveForBench(unit: CGPoint(x: space.x + 0.4, y: space.y))
        view.moveForBench(unit: CGPoint(x: space.x - 0.1, y: space.y))
        release()
        check(picks.isEmpty && sink.ops == ["?:moveCursor(1)", "?:moveCursor(-1)"], "有首选时左右滑空格仍只移动光标")
        sink.ops = []
        let digit = keys.first { $0.label == "2" }!.center
        view.beginForBench(units: [digit]); view.endForBench(unit: digit)
        check(picks.isEmpty && sink.ops == ["?:insert(2)"], "数字键仍发原编号")
        sink.ops = []
        view.systemCandidates = []
        press(); release()
        check(sink.ops == ["?:insert( )"], "无系统候选时照常输入空格")
    }

    // MARK: - 滑动删词中收起

    private static func checkDeleteCancel() {
        let pids: [String: pid_t] = ["A": 101, "B": 202]
        var front = "A"
        let sink = Sink()
        sink.front = { front }
        let controller = InputController(sink: sink, languages: [Language(label: "EN", kind: .english, recognizer: NoRecognizer())])
        let view = KeyboardView(controller: controller)
        view.frame = CGRect(x: 0, y: 0, width: 1000, height: KeyboardView.height(forWidth: 1000).rounded())
        // 读选区和延迟执行都手动完成：排着的预览读取先不送达，检查迟到的结果。
        var scheduled: [() -> Void] = []
        var selection: [String: String] = ["A": "hello world", "B": "foo bar"]
        let target = DeleteTarget(frontPID: { pids[front] },
                                  readSelectedText: { done in done(selection[front]) },
                                  after: { _, f in scheduled.append(f) })
        target.attach(to: view, controller: controller)
        func runScheduled() { let s = scheduled; scheduled = []; s.forEach { $0() } }
        let bs = KeyboardLayout.keys(for: .letters).first { $0.action == .backspace }!.center
        /// 按住退格往左滑 1.3 个键宽（选中 2 个词），不松手。
        func slide() {
            view.beginForBench(units: [bs])
            for i in 1...13 { view.moveForBench(unit: CGPoint(x: bs.x - CGFloat(i) * 0.1, y: bs.y)) }
        }
        func release() { view.endForBench(unit: CGPoint(x: bs.x - 1.3, y: bs.y)) }
        func hideAndReshow() { view.releaseForHide(); controller.reset(); view.prepareToShow() }

        // 1. 在 A 里选中后收起（焦点还在 A）：取消选区（→ 键发给 A），不删。
        slide()
        runScheduled()
        check(controller.pendingDeleteCount > 0 && view.deletePreview == "hello world",
              "删词中收起（同一 App）：收起前选中了词、读到了预览（\(controller.pendingDeleteCount) 个词，预览 \(view.deletePreview ?? "无")）")
        var mark = sink.ops.count
        hideAndReshow()
        var after = Array(sink.ops[mark...])
        check(after == ["A:collapse"], "删词中收起（同一 App）：只给 A 发一次取消选区，实际 \(after)")
        check(target.targetPID == nil, "删词中收起（同一 App）：清掉了删词目标")

        // 2. 在 A 里选中，焦点切到 B 后收起：什么都不发（→ 键会落到 B）。
        slide()
        runScheduled()
        let staleRead = { () -> [() -> Void] in
            // A 的选区又变了一次，预览读取排着还没送达（迟到的结果）。
            view.moveForBench(unit: CGPoint(x: bs.x - 1.9, y: bs.y))
            let s = scheduled; scheduled = []; return s
        }()
        front = "B"
        mark = sink.ops.count
        hideAndReshow()
        after = Array(sink.ops[mark...])
        check(after.isEmpty, "删词中切到别的 App 后收起：不发任何按键，实际 \(after)")
        check(target.targetPID == nil, "删词中切到别的 App 后收起：清掉了删词目标（还留着 \(target.targetPID.map { "\($0)" } ?? "")）")

        // 3. 重开后在 B 里删词：选中、松手时删掉；A 迟到的预览不显示。
        mark = sink.ops.count
        slide()
        staleRead.forEach { $0() }
        check(view.deletePreview == nil, "重开后在另一个 App 删词：前一次手势迟到的预览不显示（显示了 \(view.deletePreview ?? "")）")
        runScheduled()
        check(view.deletePreview == "foo bar", "重开后在另一个 App 删词：读到 B 的预览（\(view.deletePreview ?? "无")）")
        release()
        after = Array(sink.ops[mark...])
        check(after.first == "B:extend(1)" && after.last == "B:deleteSelection" && !after.contains { $0.hasPrefix("A:") },
              "重开后在另一个 App 删词：在 B 里选中并删掉，实际 \(after)")
        check(controller.canUndoDelete, "重开后在另一个 App 删词：删了之后可以撤销")

        // 4. 选区是空的（文本框本来是空的）时收起：不发 → 键（会把光标挪一格）。
        selection["B"] = ""
        slide()
        runScheduled()
        mark = sink.ops.count
        hideAndReshow()
        after = Array(sink.ops[mark...])
        check(view.deletePreview == nil && after.isEmpty, "删词中收起（选区是空的）：不发任何按键，实际 \(after)")

        // 5. 松手前焦点切走：和以前一样不删，也不发 → 键；之后在 A 里删词照常。
        selection["B"] = "foo bar"
        slide()
        runScheduled()
        front = "A"
        mark = sink.ops.count
        release()
        slide()
        runScheduled()
        release()
        after = Array(sink.ops[mark...])
        check(after.first == "A:extend(1)" && after.last == "A:deleteSelection" && !after.contains { $0.hasPrefix("B:") },
              "松手前切走 App：不删，之后在 A 里删词照常，实际 \(after)")
    }

    // MARK: - 移动中收起

    private static func checkMoveCancel() {
        let controller = InputController(sink: Sink(), languages: [Language(label: "EN", kind: .english, recognizer: NoRecognizer())])
        let view = KeyboardView(controller: controller)
        let panel = KeyboardPanel(view: view)
        guard let main = NSScreen.main?.visibleFrame else {
            check(false, "移动中收起：没有屏幕，检查不了")
            return
        }
        // 键盘靠近左边缘（往左甩一下惯性就出边缘，拖动本身没出）。窗口不显示；按它所在屏幕（panel.screen）的可用区域摆。
        let w: CGFloat = 400, h = KeyboardView.height(forWidth: w).rounded()
        panel.setFrame(CGRect(x: main.minX + 40, y: main.minY + 40, width: w, height: h), display: false)
        let vf = (panel.screen ?? NSScreen.main)?.visibleFrame ?? main
        panel.setFrame(CGRect(x: vf.minX + 40, y: vf.minY + 40, width: w, height: h), display: false)
        var mouseDown = true
        var saved = 0, docked = 0
        panel.startSystemDrag = { _ in }
        panel.isMouseDown = { mouseDown }
        panel.savePlacement = { _ in saved += 1 }
        panel.onDock = { _, _, _ in docked += 1 }
        panel.threeFingerDragOverride = true
        func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func press() -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: w / 2, y: 10), modifierFlags: [], timestamp: 0,
                               windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        /// 开始移动（和按下顶部横条一样）。
        func beginMove() { view.beginMove(with: press()) }

        // 1. 慢慢拖着时收起，然后松手：不保存位置，旧的松手轮询不再起作用。
        beginMove()
        let t0 = ProcessInfo.processInfo.systemUptime
        let m0 = NSEvent.mouseLocation
        for k in 1...5 { panel.nativeTrack(time: t0 + Double(k) * 0.016, mouse: CGPoint(x: m0.x - CGFloat(k), y: m0.y)) }
        view.releaseForHide()
        check(panel.moveStateForCheck.isEmpty, "移动中收起：拖动状态、松手轮询、移动监听、甩出判断都清掉了（还剩 \(panel.moveStateForCheck)）")
        mouseDown = false
        pump(0.2)
        check(saved == 0, "移动中收起后松手：不保存位置（保存了 \(saved) 次）")
        check(docked == 0, "移动中收起后松手：不收起成小图标（收起了 \(docked) 次）")

        // 2. 三指拖移下往左一甩、鼠标停下（甩出判断排上了）时收起：排着的判断作废，不收起成小图标。
        mouseDown = true
        beginMove()
        let t1 = ProcessInfo.processInfo.systemUptime
        let m1 = NSEvent.mouseLocation
        for k in 1...4 { panel.nativeTrack(time: t1 + Double(k) * 0.016, mouse: CGPoint(x: m1.x - 32 * CGFloat(k), y: m1.y)) }
        let queued = panel.moveStateForCheck.contains("甩出判断")
        view.releaseForHide()
        pump(0.3)
        check(queued && docked == 0, "移动中（甩出判断排着）收起：排着的判断作废，不收起成小图标（排上了 \(queued)，收起了 \(docked) 次）")
        // 3. 松手前重新展开、又开始一次移动：上一轮的回调不影响这一次。
        view.prepareToShow()
        beginMove()
        pump(0.3)
        check(docked == 0 && saved == 0 && !panel.moveStateForCheck.isEmpty && view.isMovingForCheck,
              "收起后重新展开并开始新的移动：旧回调没有收起、保存或清掉新的移动（收起 \(docked)、保存 \(saved)、视图在移动 \(view.isMovingForCheck)、面板 \(panel.moveStateForCheck)）")
        // 对照：同样一甩、不收起时会收起成小图标（上面没收起不是因为轨迹不够）。
        let t2 = ProcessInfo.processInfo.systemUptime
        let m2 = NSEvent.mouseLocation
        for k in 1...4 { panel.nativeTrack(time: t2 + Double(k) * 0.016, mouse: CGPoint(x: m2.x - 32 * CGFloat(k), y: m2.y)) }
        pump(0.3)
        check(docked == 1, "对照：同样一甩、没收起键盘时收起成小图标（收起了 \(docked) 次）")
        mouseDown = false
        pump(0.1)
        panel.cancelMove()
    }

    private static func checkVisibility() {
        typealias V = KeyboardVisibility
        // 启动时隐藏着：点进输入框弹出，离开后隐藏。
        var v = V()
        check(v.focusEntered(fullscreenBlocks: false) && v.mode == .shown, "跟着输入框：隐藏着，点进输入框弹出")
        check(v.focusLeft() && v.mode == .hidden && !v.hiddenByUser, "跟着输入框：离开输入框后隐藏，不算主动隐藏")
        check(v.focusEntered(fullscreenBlocks: false) && v.mode == .shown, "跟着输入框：自动隐藏后再点进输入框照样弹出")
        // 快捷键 / 四指 / 菜单隐藏：不再弹，直到主动叫出。
        v.userToggle()
        check(v.mode == .hidden && v.hiddenByUser, "跟着输入框：快捷键隐藏记为主动隐藏")
        check(!v.focusEntered(fullscreenBlocks: false) && v.mode == .hidden, "跟着输入框：主动隐藏后点进输入框不弹")
        check(!v.focusEntered(fullscreenBlocks: false) && v.mode == .hidden, "跟着输入框：再换一个输入框也不弹")
        v.userToggle()
        check(v.mode == .shown && !v.hiddenByUser, "跟着输入框：快捷键叫出后恢复")
        check(v.focusLeft() && v.focusEntered(fullscreenBlocks: false), "跟着输入框：叫出过一次后恢复自动弹出")
        // 隐藏按钮也算主动隐藏；点贴边小图标、主动显示都算叫出。
        v = V(); v.userShow(); v.userHide()
        check(!v.focusEntered(fullscreenBlocks: false), "跟着输入框：隐藏按钮隐藏后不弹")
        v.userShow()
        check(v.mode == .shown && !v.hiddenByUser, "跟着输入框：主动显示后恢复")
        // 贴边小图标：照样弹出，离开后回到小图标；全屏时不弹。
        v = V(); v.userShow(); v.dock()
        check(!v.focusEntered(fullscreenBlocks: true) && v.mode == .docked, "跟着输入框：贴边小图标、前台全屏时不弹")
        check(v.focusEntered(fullscreenBlocks: false) && v.mode == .shown, "跟着输入框：贴边小图标时照样弹出")
        check(v.focusLeft() && v.mode == .docked, "跟着输入框：从小图标弹出的，离开后回到小图标")
        check(v.focusEntered(fullscreenBlocks: false) && v.focusLeft() && v.mode == .docked, "跟着输入框：小图标反复弹出、收回")
        // 从小图标弹出后用户自己操作过：不再回小图标。
        _ = v.focusEntered(fullscreenBlocks: false); v.userToggle()
        check(v.mode == .hidden && v.hiddenByUser, "跟着输入框：小图标弹出后按快捷键，按主动隐藏处理")
        v = V(); v.userShow(); v.dock(); _ = v.focusEntered(fullscreenBlocks: false); v.userShow()
        check(v.focusLeft() && v.mode == .hidden, "跟着输入框：小图标弹出后主动显示过，离开输入框时普通隐藏")
        // 隐藏着、全屏时不弹；快捷键在全屏藏起来时直接显示。
        v = V()
        check(!v.focusEntered(fullscreenBlocks: true) && v.mode == .hidden, "跟着输入框：前台全屏时不弹")
        v.userShow(); v.userToggle(forceShow: true)
        check(v.mode == .shown && !v.hiddenByUser, "快捷键：全屏藏起来时直接显示")
        // 已经显示：焦点进入不变，离开才隐藏。
        v = V(); v.userShow()
        check(!v.focusEntered(fullscreenBlocks: false) && v.mode == .shown, "跟着输入框：已经显示时焦点进入不变")
    }

    // MARK: - 实时首选限频

    /// 用 LivePreviewBench 的虚拟时钟滑几个英文词（每个词马上松手、中途和最后停顿各一遍），比较限频和不限频。
    private static func checkLivePreviewThrottle() {
        let langs = AppDelegate.loadLanguages().filter { $0.kind == .english }
        guard !langs.isEmpty else { check(false, "实时首选限频：读不到英文词表"); return }
        typealias B = LivePreviewBench
        let strokes = ["hello", "world", "people"].enumerated().flatMap { i, w in
            [false, true].compactMap { B.makeStroke(lang: "en", word: w, hold: $0, seed: UInt64(50 + i)) }
        }
        let first = B.Rig(languages: langs)
        let ideals = strokes.map { s -> [String?] in
            let id = B.ideal(s, controller: first.controller)
            _ = B.simulate(s, rig: first, throttle: .off, ideal: id)
            return id
        }
        func run(_ t: LivePreviewThrottle, liveTop: Bool = true) -> (results: [B.StrokeResult], text: String) {
            let rig = B.Rig(languages: langs, liveTop: liveTop)
            return (zip(strokes, ideals).map { B.simulate($0, rig: rig, throttle: t, ideal: $1) }, rig.sink.text)
        }
        let off = run(.off), on = run(.standard), hidden = run(.standard, liveTop: false)
        let t = LivePreviewThrottle.standard
        let mismatches = on.results.flatMap(\.settleMismatch)
        check(mismatches.isEmpty && on.results.flatMap(\.settle).count == strokes.filter(\.hold).count * 2,
              "实时首选限频：停手后补算，气泡的字和到这一点为止的完整识别一样（\(mismatches.first ?? "6 次停顿都对")）")
        check(off.results.flatMap(\.settleMismatch).isEmpty, "实时首选不限频：停手后气泡的字同样对")
        let maxSettle = on.results.flatMap(\.settle).max() ?? .infinity
        check(maxSettle <= t.settle + 0.05, String(format: "实时首选限频：停住后 %.0f ms 内显示对（上限 %.0f ms + 识别）", maxSettle * 1000, t.settle * 1000))
        let gaps = on.results.flatMap { zip($0.starts, $0.starts.dropFirst()).map { $1 - $0 } }
        check(!gaps.isEmpty && gaps.min()! >= t.interval - 0.0002,
              String(format: "实时首选限频：两次开始识别至少隔 %.0f ms（最短 %.1f ms）", t.interval * 1000, (gaps.min() ?? -1) * 1000))
        let nOff = off.results.map(\.previews).reduce(0, +), nOn = on.results.map(\.previews).reduce(0, +)
        check(nOn > 0 && nOn * 3 < nOff * 2, "实时首选限频：识别次数至少少三分之一（\(nOff) → \(nOn)）")
        check((off.results + on.results).allSatisfy { $0.lateStarts == 0 }, "实时首选：松手后不再开始识别")
        check(!off.text.isEmpty && on.text == off.text && hidden.text == off.text, "实时首选限频、关掉实时首选：松手出的字不变（\(off.text)）")
        check(hidden.results.allSatisfy { $0.previews == 0 && $0.changes == 0 }, "关掉实时首选：滑动中不识别、不显示气泡")
    }

    // MARK: - 实时首选的省算搜索

    /// 中英文的单词（带冲过头的拐角）和一笔两三个词的长轨迹，沿途隔几个点比一次。
    private static func checkLivePreviewSearch() {
        for lang in AppDelegate.loadLanguages() {
            guard let decoder = lang.recognizer as? PathDecoder else { continue }
            let english = lang.kind == .english, code = english ? "en" : "zh", name = english ? "英文" : "中文"
            let common = Array(LivePreviewBench.words(code, count: .max).prefix(300))
            guard common.count == 300 else { check(false, "实时首选省算搜索：读不到\(name)词单（要在仓库根目录运行）"); continue }
            var rng = SeededRandom(seed: 1224)
            func paths(_ words: [String], sloppy: Bool) -> [[CGPoint]] {
                words.map { SwipeSynth.path(for: $0, noise: 0.2, sloppy: sloppy, rng: &rng) }
            }
            let single = paths((0..<4).map { common[$0 * 61 + 20] }, sloppy: true)
            let multi = paths(LivePreviewBench.multiWords(code, count: 2), sloppy: false)

            // 走 App 的路径（previewWork）比气泡的字和 CPU，两种搜索轮流先跑。
            let controller = InputController(sink: Snapshot.RecordingTextSink(), languages: [lang])
            var compared = 0, wrong: [String] = [], cpu = [0.0, 0.0]
            for path in single + multi {
                for k in stride(from: 4, to: path.count, by: 5) {
                    var text: [String?] = [nil, nil]
                    for m in compared.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                        controller.previewUsesFullSearch = m == 0
                        let work = controller.previewWork(Array(path[...k]))
                        let c = LivePreviewBench.threadCPU()
                        text[m] = autoreleasepool { KeyboardView.bubbleText(for: work()) }
                        cpu[m] += LivePreviewBench.threadCPU() - c
                    }
                    compared += 1
                    if text[0] != text[1] { wrong.append("\(text[1] ?? "-") 应为 \(text[0] ?? "-")") }
                }
            }
            check(compared > 50 && wrong.isEmpty,
                  "实时首选省算搜索（\(name)）：滑动途中 \(compared) 处的字和完整识别相同（不同 \(wrong.count) 处 \(wrong.first ?? "")）")
            check(cpu[1] < cpu[0] * 0.7, String(format: "实时首选省算搜索（%@）：CPU 是完整识别的 %.0f%%（上限 70%%）", name, cpu[1] / cpu[0] * 100))

            // 个人词库的加分会让代价变小：加到上限，连同上下文，再比一遍（单元、提示、分数都要相同）。
            let lexicon = UserLexicon()
            for i in 0..<100 {
                for _ in 0..<8 { lexicon.learn([common[i], common[i * 3]], in: lang.kind, after: common[i * 2]) }
            }
            compared = 0
            var differ = 0
            for (i, path) in (single + multi).enumerated() {
                for k in stride(from: 4, to: path.count, by: 7) {
                    let pre = Array(path[...k]), context = english ? common[i * 2] : nil
                    compared += 1
                    if decoder.recognizeTop(pre, context: context, userLexicon: lexicon)
                        != decoder.recognize(pre, limit: 1, context: context, userLexicon: lexicon).first { differ += 1 }
                }
            }
            // 学满的常见词对：后一个词的加分超过它自己的代价，快滑完时总代价会变小（剪枝没留余量时这里会错）。
            if english {
                let pairs = UserLexicon()
                for p in [["united", "states"], ["want", "to"], ["going", "to"]] {
                    for _ in 0..<8 { pairs.learn(p, in: .english, after: nil) }
                }
                for word in ["ofunitedstates", "thewantto", "yougoingto"] {
                    for path in paths(Array(repeating: word, count: 4), sloppy: false) {
                        for k in stride(from: path.count * 3 / 4, to: path.count, by: 2) {
                            let pre = Array(path[...k])
                            compared += 1
                            if decoder.recognizeTop(pre, userLexicon: pairs)
                                != decoder.recognize(pre, limit: 1, userLexicon: pairs).first { differ += 1 }
                        }
                    }
                }
            }
            check(compared > 40 && differ == 0, "实时首选省算搜索（\(name)）：带个人词库时 \(compared) 处的首选和完整识别相同（不同 \(differ) 处）")
        }
    }
}
