import AppKit
import ApplicationServices

/// 跟着输入框读焦点元素、密码框判断少发跨进程调用（2026-12-12）的检查，`--check-logic` 里跑。
/// 辅助功能接口换成假的元素（数调用次数），和以前的读法（`legacyInfo`、每次都读的密码框判断）逐项对照。
extension AppLogicChecks {
    /// 假的辅助功能元素：属性表里没有的算读不到。每个方法算一次跨进程调用。
    final class FakeElement: AXElementReading {
        var attrs: [String: CFTypeRef] = [:]
        var settable = false
        /// 批量读整个失败（个别 App 不支持、超时）。
        var batchFails = false
        /// 批量读里读不到的那一格用 kCFNull（否则用 AXError 类型的 AXValue）。
        var missingAsNull = false
        /// 按范围取位置（辅助功能坐标），nil 是读不到。
        var bounds: (CFRange) -> CGRect? = { _ in nil }
        var calls = 0

        func value(_ attribute: String) -> CFTypeRef? { calls += 1; return attrs[attribute] }
        func values(_ attributes: [String]) -> [CFTypeRef]? {
            calls += 1
            if batchFails { return nil }
            return attributes.map { a in
                if let v = attrs[a] { return v }
                if missingAsNull { return kCFNull }
                var e = AXError.noValue
                return AXValueCreate(.axError, &e)!
            }
        }
        func isSettable(_ attribute: String) -> Bool { calls += 1; return attribute == kAXValueAttribute && settable }
        func value(_ attribute: String, parameter: CFTypeRef) -> CFTypeRef? {
            calls += 1
            guard attribute == kAXBoundsForRangeParameterizedAttribute else { return nil }
            var r = CFRange()
            guard AXValueGetValue(parameter as! AXValue, .cfRange, &r), var rect = bounds(r) else { return nil }
            return AXValueCreate(.cgRect, &rect)
        }
    }

    static func axPoint(_ x: CGFloat, _ y: CGFloat) -> CFTypeRef { var p = CGPoint(x: x, y: y); return AXValueCreate(.cgPoint, &p)! }
    static func axSize(_ w: CGFloat, _ h: CGFloat) -> CFTypeRef { var s = CGSize(width: w, height: h); return AXValueCreate(.cgSize, &s)! }
    static func axRange(_ loc: Int, _ len: Int) -> CFTypeRef { var r = CFRange(location: loc, length: len); return AXValueCreate(.cfRange, &r)! }

    /// 各种焦点元素。名字、元素、跟着输入框读的话预计几次调用（以前、现在）。
    static func focusScenarios() -> [(name: String, make: () -> FakeElement, calls: (old: Int, new: Int)?)] {
        func el(_ role: String?, range: CFTypeRef? = nil, settable: Bool = false, pos: Bool = true, size: Bool = true,
                bounds: @escaping (CFRange) -> CGRect? = { _ in nil }) -> FakeElement {
            let e = FakeElement()
            if let role { e.attrs[kAXRoleAttribute] = role as CFString }
            if let range { e.attrs[kAXSelectedTextRangeAttribute] = range }
            if pos { e.attrs[kAXPositionAttribute] = axPoint(100, 200) }
            if size { e.attrs[kAXSizeAttribute] = axSize(300, 24) }
            e.settable = settable
            e.bounds = bounds
            return e
        }
        // 光标在第 5 个字后、选区为空：空选区给全 0（像 TextEdit），前一个字有位置。
        let emptyThenPrev: (CFRange) -> CGRect? = { r in r.length == 0 ? .zero : CGRect(x: 110 + CGFloat(r.location) * 8, y: 204, width: 8, height: 16) }
        return [
            ("文本框（空选区，退到前一个字）", { el(kAXTextFieldRole, range: axRange(5, 0), settable: true, bounds: emptyThenPrev) }, (8, 3)),
            ("文本区域（选区直接有位置）", { el(kAXTextAreaRole, range: axRange(3, 2), bounds: { _ in CGRect(x: 120, y: 204, width: 16, height: 16) }) }, (7, 2)),
            ("搜索框（光标在开头，试后一个字）", { el("AXSearchField", range: axRange(0, 0), bounds: { r in r.length == 0 ? nil : CGRect(x: 105, y: 204, width: 8, height: 16) }) }, (8, 3)),
            ("文本框，读不到光标位置", { el(kAXTextFieldRole, range: axRange(5, 0)) }, (9, 4)),
            ("文本框，没有选区属性", { el(kAXTextFieldRole) }, (6, 1)),
            ("按钮", { el(kAXButtonRole) }, (6, 1)),
            ("网页区域（有选区、值不能改）", { el("AXWebArea", range: axRange(0, 0), bounds: emptyThenPrev) }, (8, 2)),
            ("地址栏下拉建议（静态文字，值可改、有选区）", { el(kAXStaticTextRole, range: axRange(2, 0), settable: true, bounds: emptyThenPrev) }, (8, 1)),
            ("列表行（建议）", { el(kAXRowRole) }, (6, 1)),
            ("网页里可编辑的元素（AXGroup，值可改、有选区）", { el(kAXGroupRole, range: axRange(1, 0), settable: true, bounds: emptyThenPrev) }, (8, 4)),
            ("AXGroup 值可改、没有选区", { el(kAXGroupRole, settable: true) }, (6, 1)),
            ("没有角色", { el(nil) }, (6, 1)),
            ("有位置没大小", { el(kAXTextFieldRole, range: axRange(1, 0), size: false, bounds: emptyThenPrev) }, (8, 3)),
            ("没有位置", { el(kAXTextFieldRole, range: axRange(1, 0), pos: false, bounds: emptyThenPrev) }, (7, 3)),
        ]
    }

    static func checkFocusReading() {
        var oldTotal = 0, newTotal = 0
        for (name, make, calls) in focusScenarios() {
            for variant in ["", "（批量读里缺的是 kCFNull）", "（批量读整个失败）"] {
                func mk() -> FakeElement {
                    let e = make()
                    e.missingAsNull = variant.contains("kCFNull")
                    e.batchFails = variant.contains("整个失败")
                    return e
                }
                let le = mk(), ne = mk(), pe = mk()
                let legacy = FocusReader.legacyInfo(of: le)
                let now = FocusReader.info(of: ne)
                let probe = FocusReader.info(of: pe, caretAlways: true)
                // 跟着输入框用到的：角色、能不能输入、输入框；能输入时还有光标。不能输入时光标不读（nil）。
                let expected = FocusReader.Focus(field: legacy.field, caret: legacy.editable ? legacy.caret : nil, role: legacy.role, editable: legacy.editable)
                check(now == expected, "焦点读取 \(name)\(variant)：和以前一致（角色 \(now.role)，可输入 \(now.editable)，"
                      + "输入框 \(now.field != nil)，光标 \(now.caret != nil)）")
                check(probe == legacy, "焦点读取 \(name)\(variant)：--probe-focus（都读光标）和以前完全一致")
                if variant.isEmpty, let calls {
                    oldTotal += le.calls; newTotal += ne.calls
                    check(le.calls == calls.old && ne.calls == calls.new,
                          "焦点读取 \(name)：调用次数 以前 \(le.calls)（应为 \(calls.old)），现在 \(ne.calls)（应为 \(calls.new)）")
                }
                if variant.contains("整个失败") {
                    check(ne.calls <= le.calls + 1, "焦点读取 \(name)\(variant)：退回一个个读，调用 \(ne.calls) 次，以前 \(le.calls) 次")
                }
            }
        }
        check(newTotal * 2 < oldTotal, "焦点读取：各情况合计调用 以前 \(oldTotal)，现在 \(newTotal)")
        checkFocusSecure()
    }

    // MARK: - 密码框判断

    /// 假的世界：前台 App、焦点是哪种元素、键盘显不显示。读取在“后台”排队，tick 时按当时的焦点给结果。
    private final class SecureWorld {
        enum Field { case plain, password, unreadable }
        var field = Field.plain
        var visible = false
        var frontIsSelf = false
        let tracker = FocusSecureTracker()
        var pending: [(Bool) -> Void] = []
        var reads = 0

        init(alwaysRead: Bool) {
            tracker.keyboardVisible = { [unowned self] in self.visible }
            tracker.frontPID = { [unowned self] in self.frontIsSelf ? 1 : 42 }
            tracker.selfPID = 1
            tracker.query = { [unowned self] _, done in self.reads += 1; self.pending.append(done) }
            if alwaysRead { tracker.shouldRead = { _, _ in true } }   // 以前的做法：每次都读
        }

        /// 后台读完：按现在的焦点给结果（读不到的当成是密码框，和 focusedIsSecure 一样）。
        func tick() {
            let answer = field != .plain
            let p = pending; pending = []
            for done in p { done(answer) }
        }
    }

    static func checkFocusSecure() {
        // 1. 键盘显示着，从普通输入框按 Tab 到密码框：马上作废，读完是 true。
        do {
            let w = SecureWorld(alwaysRead: false)
            w.visible = true
            w.tracker.refresh(.focusChange); w.tick()
            let before = w.tracker.value
            w.field = .password
            w.tracker.refresh(.focusChange)
            let during = w.tracker.value
            w.tick()
            check(before == false && during == nil && w.tracker.value == true,
                  "密码框：键盘显示时换到密码框，先作废（\(String(describing: during))）、读完是密码框（\(String(describing: w.tracker.value))）")
        }
        // 2. 键盘隐藏时换到密码框：不读，留着 nil；显示键盘时一定读，读完前是 nil、读完是 true。
        do {
            let w = SecureWorld(alwaysRead: false)
            w.visible = true
            w.tracker.refresh(.focusChange); w.tick()
            w.visible = false
            w.field = .password
            let readsBefore = w.reads
            w.tracker.refresh(.focusChange); w.tracker.refresh(.click); w.tracker.refresh(.appActivated)
            let hiddenReads = w.reads - readsBefore
            let hiddenValue = w.tracker.value
            w.tracker.refresh(.keyboardShown)   // apply：窗口还没出来
            let showRead = w.reads - readsBefore - hiddenReads
            w.visible = true
            let beforeRead = w.tracker.value
            w.tick()
            check(hiddenReads == 0 && hiddenValue == nil && showRead == 1 && beforeRead == nil && w.tracker.value == true,
                  "密码框：键盘隐藏时不读（\(hiddenReads) 次）、值是 nil（\(String(describing: hiddenValue))），显示时读 \(showRead) 次，读完是密码框")
        }
        // 3. 隐藏前在读的结果迟到：显示键盘后重读，旧结果不算。
        do {
            let w = SecureWorld(alwaysRead: false)
            w.visible = true
            w.tracker.refresh(.focusChange)          // 普通输入框，在读
            let started = w.pending.popLast()
            check(started != nil && w.pending.isEmpty, "密码框：键盘显示时换焦点会读")
            let stale = started ?? { _ in }
            w.visible = false
            w.field = .password
            w.tracker.refresh(.focusChange)
            w.tracker.refresh(.keyboardShown); w.visible = true
            stale(false)                               // 旧的“不是密码框”迟到
            let afterStale = w.tracker.value
            w.tick()
            check(afterStale == nil && w.tracker.value == true, "密码框：迟到的旧结果不算（\(String(describing: afterStale))），重读后是密码框")
        }
        // 4. 随机操作对照以前的做法（每次都读）：键盘显示着的每一刻值都一样；任何时刻现在是 false 时以前也是 false。
        do {
            var seed: UInt64 = 0x5eed_f0c5
            func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
            let now = SecureWorld(alwaysRead: false), old = SecureWorld(alwaysRead: true)
            var visibleMismatch = 0, unsafeFalse = 0, visibleSteps = 0, hiddenFalseSteps = 0
            let fields: [SecureWorld.Field] = [.plain, .password, .unreadable]
            for _ in 0..<20000 {
                let op = next(9)
                for w in [now, old] {
                    switch op {
                    case 0, 1: break   // 下面统一改焦点
                    case 2: w.tracker.refresh(.click)
                    case 3: w.tracker.refresh(.appActivated)
                    case 4: if !w.visible { w.tracker.refresh(.keyboardShown); w.visible = true }   // apply 显示
                    case 5: w.visible = false                                                        // apply 隐藏（不重读）
                    case 6, 7: w.tick()
                    default: w.frontIsSelf.toggle(); w.tracker.refresh(.appActivated)
                    }
                }
                if op <= 1 {
                    let f = fields[next(3)]
                    for w in [now, old] { w.field = f; w.tracker.refresh(.focusChange) }
                }
                if now.visible { visibleSteps += 1; if now.tracker.value != old.tracker.value { visibleMismatch += 1 } }
                else if old.tracker.value == false { hiddenFalseSteps += 1 }
                if now.tracker.value == false, old.tracker.value != false { unsafeFalse += 1 }
            }
            check(visibleMismatch == 0 && visibleSteps > 1000,
                  "密码框：随机 2 万步，键盘显示的 \(visibleSteps) 步里和以前不一样的 \(visibleMismatch) 步")
            check(unsafeFalse == 0 && hiddenFalseSteps > 100,
                  "密码框：现在判成“不是密码框”而以前不是的 \(unsafeFalse) 步（隐藏时以前是 false 的 \(hiddenFalseSteps) 步）")
            check(now.reads < old.reads, "密码框：随机 2 万步，读的次数 以前 \(old.reads)，现在 \(now.reads)")
        }
    }
}
