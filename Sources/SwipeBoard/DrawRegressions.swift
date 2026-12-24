import AppKit
import SwipeCore

/// 测速（--bench-draw）最后的几项回归检查：空闲预画的调度和图片缓存在几种少见的情况下不出错
/// （2026-11-29 代码审核报的四条）。放在测速最后，不改变前面各项的测量条件；不计入耗时和缓存大小。
/// 调度没按要求跑（该停的没停、该画的没画）计入 draw_prewarm_miss，图的尺寸、内容不对计入 draw_stale_px。
enum DrawRegressions {
    struct Result {
        var prewarm: [String] = []
        var stale: [String] = []
    }

    /// finishRecognitions：把测速里排着的识别跑完，返回跑了几次（检查收起时没把那一笔交给识别）。
    /// takePreviews：取走排着的实时首选任务（每个调用一次就算完并送达结果），和松手识别是两个队列。
    static func run(view: KeyboardView, clock: BenchClock, controller: InputController,
                    takePreviews: () -> [() -> Void], finishRecognitions: () -> Int) -> Result {
        var r = Result()
        let oldFresh = view.onFreshRender
        var fresh: [String] = []
        view.onFreshRender = { fresh.append($0) }
        defer { view.onFreshRender = oldFresh }
        func key(_ label: String) -> Key { KeyboardLayout.keys(for: controller.layer).first { $0.label == label }! }
        func keyCenter(_ a: KeyAction) -> CGPoint { KeyboardLayout.keys(for: controller.layer).first { $0.action == a }!.center }
        /// 做 f，返回这期间现画的大图（按键底图、浮起的小图、放大字母、没有底的顶层；普通按键小图很便宜，不算）。
        func bigRenders(_ f: () -> Void) -> [String] {
            fresh = []
            f()
            view.commitForBench()
            return fresh.filter { !$0.hasPrefix("按键小图") && $0 != "顶层（铺底）" }
        }
        /// 光标移到键上、按下、松开，返回现画的大图。
        func tap(_ label: String) -> [String] {
            let c = key(label).center
            return bigRenders { view.hoverForBench(unit: c) } + bigRenders { view.beginForBench(units: [c]) }
                + bigRenders { view.endForBench(unit: c) }
        }
        var big = BigScreenOptions()
        big.enabled = true

        // 1. 拖动、缩放窗口期间不预画（预画在主线程，和缩放事件抢；尺寸一变画好的又作废），松手后重新计空闲时间。
        do {
            view.bigScreen = big
            view.reshowForBench()
            view.commitForBench()
            let frame0 = view.frame
            view.setResizingForProbe(true)
            view.commitForBench()
            var drawn = 0
            // 按住缩放手柄拖 0.5 秒（每 0.05 秒变一次大小），再按住不动 1 秒。
            for i in 1...10 {
                let w = frame0.width + CGFloat(i) * 4
                view.frame = CGRect(x: 0, y: 0, width: w, height: KeyboardView.height(forWidth: w).rounded())
                view.commitForBench()
                drawn += clock.idle(0.05)
            }
            drawn += clock.idle(1)
            if drawn > 0 { r.prewarm.append("缩放窗口期间预画了 \(drawn) 张") }
            view.setResizingForProbe(false)
            view.commitForBench()
            let soon = clock.idle(KeyboardView.prewarmDelay - 0.05)
            if soon > 0 { r.prewarm.append("缩放松手后不到 \(KeyboardView.prewarmDelay) 秒就预画了 \(soon) 张") }
            if clock.idle(1) == 0 { r.prewarm.append("缩放松手后空闲 1 秒没有预画") }
            view.frame = frame0
            view.commitForBench()
            clock.idleUntilQuiet()
        }

        // 2. 按着键盘（滑动中、退格删词中）收起，视图收不到松手：收起时取消这一笔，不出字、不留半截状态，
        //    重新显示后预画照常。
        do {
            view.bigScreen = big
            view.commitForBench()
            clock.idleUntilQuiet()
            var rng = SeededRandom(seed: 23)
            let path = SwipeSynth.path(for: "people", noise: 0.2, rng: &rng)
            _ = finishRecognitions()
            view.beginForBench(units: path)
            for p in path.prefix(8).dropFirst() { view.moveForBench(unit: p) }
            view.commitForBench()
            let shown = bigRenders { view.reshowForBench() }.filter { $0.hasPrefix("放大字母") }
            if !shown.isEmpty { r.prewarm.append("滑动中收起，重新显示时画了 \(shown)") }
            let drawn = clock.idle(4)
            if drawn == 0 { r.prewarm.append("滑动中收起，重新显示后空闲 4 秒预画 0 张") }
            // 之后才收到的松手（窗口里可能有）不能把取消的那一笔交给识别。
            view.endForBench(unit: path.last!)
            view.commitForBench()
            if finishRecognitions() > 0 { r.prewarm.append("滑动中收起后，迟到的松手把这一笔交给了识别") }
            let miss = tap("a")
            if !miss.isEmpty { r.prewarm.append("滑动中收起，重新显示后第一次点 a 现画了 \(miss)") }

            let bs = keyCenter(.backspace)
            view.beginForBench(units: [bs])
            for i in 1...13 { view.moveForBench(unit: CGPoint(x: bs.x - CGFloat(i) * 0.1, y: bs.y)) }
            view.commitForBench()
            if controller.pendingDeleteCount == 0 { r.stale.append("退格左滑没选中词，删词中收起检查不到") }
            view.reshowForBench()
            view.commitForBench()
            if controller.pendingDeleteCount != 0 { r.prewarm.append("删词中收起，还留着选中的 \(controller.pendingDeleteCount) 个词") }
            view.endForBench(unit: CGPoint(x: bs.x - 1.3, y: bs.y))
            view.commitForBench()
            if controller.canUndoDelete { r.prewarm.append("删词中收起后，迟到的松手删了词") }
            if clock.idle(4) == 0 { r.prewarm.append("删词中收起，重新显示后空闲 4 秒预画 0 张") }
            if view.staleForBench() != 0 { r.stale.append("删词中收起，重新显示后有漏画") }
            clock.idleUntilQuiet()

            // 滑动中收起时，实时首选的任务已经排上、结果还没回来：收起、展开、开始下一笔（已经在滑）之后才送达，
            // 气泡不能显示上一笔的结果；送达后下一笔的实时首选照常排上、显示。收起（cancelGesture）和开始下一笔（begin）
            // 都会让这一笔的编号作废，两处都去掉时这里会报（2026-11-29 试过）。
            for p in takePreviews() { p() }   // 先送达前面留下的，从空队列开始
            _ = finishRecognitions()
            view.commitForBench()
            var rng2 = SeededRandom(seed: 29)
            let old = SwipeSynth.path(for: "weather", noise: 0.2, rng: &rng2)
            let next = SwipeSynth.path(for: "morning", noise: 0.2, rng: &rng2)
            view.beginForBench(units: old)
            for p in old.prefix(10).dropFirst() { view.moveForBench(unit: p) }
            view.commitForBench()
            let stalePreviews = takePreviews()
            if stalePreviews.isEmpty { r.stale.append("滑动中没有排上实时首选，收起时迟到的结果检查不到") }
            view.reshowForBench()
            view.commitForBench()
            view.beginForBench(units: next)
            for p in next.prefix(10).dropFirst() { view.moveForBench(unit: p) }
            view.commitForBench()
            for p in stalePreviews { p() }
            view.commitForBench()
            if let b = view.bubbleTextForBench { r.stale.append("滑动中收起后，上一笔迟到的实时首选显示在下一笔的气泡里（\(b)）") }
            let fresh = takePreviews()
            for p in fresh { p() }
            view.commitForBench()
            if fresh.isEmpty || view.bubbleTextForBench == nil {
                r.stale.append("滑动中收起后，下一笔的实时首选没有排上或没显示（排上 \(fresh.count) 个）")
            }
            view.endForBench(unit: next.last!)
            view.commitForBench()
            _ = finishRecognitions()
            view.commitForBench()
            clock.idleUntilQuiet()
        }

        // 3. 窗口换到像素倍数不同的屏幕（2 倍 ↔ 1 倍）：各层按新倍数排版，不用旧倍数的图。
        //    先在 1 倍预画，换到 2 倍按住 a，再换回 1 倍。窗口里 AppKit 会发 viewDidChangeBackingProperties，
        //    还会把各层标成要重画：先只标重画、不发通知（检查取图时核对尺寸），再发通知（检查重新排版）。
        do {
            let scale0 = PaintView.fallbackScale, frame0 = view.frame
            func setScale(_ s: CGFloat, notify: Bool = true) {
                PaintView.fallbackScale = s
                if notify { view.viewDidChangeBackingProperties() }
                view.markAllDirtyForBench()
                view.commitForBench()
            }
            // 真实窗口里大屏模式的大小（2380 pt 宽、2 倍像素的图太大）。
            view.frame = CGRect(x: 0, y: 0, width: 530, height: KeyboardView.height(forWidth: 530).rounded())
            view.bigScreen = big
            setScale(1)
            clock.idleUntilQuiet()
            setScale(2)
            let a = key("a").center
            view.hoverForBench(unit: a)
            view.beginForBench(units: [a])
            view.commitForBench()
            setScale(1, notify: false)
            for m in view.layerSizeMismatchForBench(checkGrid: false) { r.stale.append("2 倍按住 a 换到 1 倍（取图）：\(m)") }
            setScale(2)
            setScale(1)
            for m in view.layerSizeMismatchForBench(checkGrid: true) { r.stale.append("2 倍按住 a 换到 1 倍：\(m)") }
            if view.staleForBench() != 0 { r.stale.append("2 倍按住 a 换到 1 倍后有漏画") }
            view.endForBench(unit: a)
            view.commitForBench()
            clock.idleUntilQuiet()
            for k in KeyboardLayout.keys(for: .letters) where k.isLetter {
                view.hoverForBench(unit: k.center)
                view.beginForBench(units: [k.center])
                view.commitForBench()
                for m in view.layerSizeMismatchForBench(checkGrid: true) { r.stale.append("换回 1 倍后按住 \(k.label)：\(m)") }
                view.endForBench(unit: k.center)
                view.commitForBench()
            }
            if view.staleForBench() != 0 { r.stale.append("换回 1 倍后点每个字母，有漏画") }
            view.hoverForBench(unit: CGPoint(x: -5, y: -5))
            PaintView.fallbackScale = scale0
            view.frame = frame0
            view.viewDidChangeBackingProperties()
            view.commitForBench()
            clock.idleUntilQuiet()
        }

        // 4. 打开“弹出放大字母”（主题、字号不变）：预画要重新开始，第一次点键不用现画。
        do {
            var o = big
            o.popup = false
            view.bigScreen = o
            view.reshowForBench()
            view.commitForBench()
            clock.idleUntilQuiet()
            o.popup = true
            view.bigScreen = o
            view.commitForBench()
            let drawn = clock.idle(4)
            if drawn == 0 { r.prewarm.append("打开弹出放大字母后空闲 4 秒预画 0 张") }
            let miss = tap("s")
            if !miss.isEmpty { r.prewarm.append("打开弹出放大字母后第一次点 s 现画了 \(miss)") }
        }

        // 5. 浮起、弹出放大字母时收起（各层的图都清掉），重新显示后再浮起、按下同一个键：底子图层要重新挂图。
        do {
            view.bigScreen = big
            view.commitForBench()
            let g = key("g").center
            for round in ["收起前", "重新显示后"] {
                view.hoverForBench(unit: g)
                view.commitForBench()
                if view.staleForBench() != 0 { r.stale.append("\(round)浮起 g 有漏画") }
                view.beginForBench(units: [g])
                view.commitForBench()
                if view.staleForBench() != 0 { r.stale.append("\(round)按下 g（放大字母）有漏画") }
                if round == "收起前" { view.reshowForBench(); view.commitForBench() }
            }
            view.endForBench(unit: g)
            view.commitForBench()
        }

        view.hoverForBench(unit: CGPoint(x: -5, y: -5))
        view.bigScreen = BigScreenOptions()
        view.commitForBench()
        clock.idleUntilQuiet()
        return r
    }
}
