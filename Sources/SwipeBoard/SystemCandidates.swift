import AppKit
import ApplicationServices

/// 读取系统拼音的候选词，并能选中其中一个。
///
/// 系统拼音的候选窗挂在前台 App 自己的进程里（2026-11-27 在 TextEdit 里探测到）：
/// 一个窗口 → AXList（标识 InputMethodCandidateList）→ 每个候选一个 AXButton，Title 是候选文字。
/// 有辅助功能权限就能读到，也可以对按钮执行 AXPress 选中。
///
/// 所有辅助功能调用都放在后台队列：前台 App 是 SwipeBoard 自己（测试平台）时，
/// 在主线程上查询自己会卡住（主线程要负责回答这个查询）。
final class SystemCandidates {
    struct Snapshot {
        let pid: pid_t
        let titles: [String]
        fileprivate let focus: AXUIElement
        fileprivate let buttons: [AXUIElement]
        /// 调试用（探测工具选第 1 个候选）。
        var firstButton: AXUIElement? { buttons.first }
    }

    // 只有经 AXPress 确认的标题才能进入联想。分段选词期间保留已选部分。
    private var selected: (focus: AXUIElement, text: String)?
    var onCommitted: ((String) -> Void)?
    /// 点选了一段，还没确认上屏的是什么就被打断（接着打了下一段、换了输入框、没读到）。
    var onLost: (() -> Void)?
    private var awaiting = false

    private let queue = DispatchQueue(label: "SwipeBoard.SystemCandidates")
    private var generation = 0
    private(set) var current: Snapshot?

    /// 候选变化时在主线程调用。
    var onChange: (([String]) -> Void)?

    /// 旧按钮已作废。候选栏可以暂留画面，等新的候选或上屏确认后再换。
    var onSettled: (() -> Void)?

    /// 输入之后调用：隔一小段时间读两次（输入法更新候选窗有延迟）。
    func refreshSoon() {
        invalidateButtons()
        scheduleReads()
    }

    private func scheduleReads() {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { clear(); return }
        let gen = generation
        for delay in [0.06, 0.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, gen == self.generation else { return }
                self.readNow(pid: pid, generation: gen, final: delay == 0.25)
            }
        }
    }

    func clear() {
        invalidateButtons()
        onSettled?()
    }

    /// 检查用：当作刚点选了一段。
    func awaitForCheck() { awaiting = true }

    func invalidateButtons() {
        generation += 1
        selected = nil
        if awaiting { awaiting = false; onLost?() }
        if current != nil {
            current = nil
            onChange?([])
        }
    }

    private func isCurrent(_ gen: Int, pid: pid_t) -> Bool {
        gen == generation && pid == NSWorkspace.shared.frontmostApplication?.processIdentifier && InputSourceGuard.pinyinActive
    }

    /// 点一次只用一次快照。排队期间可能又打了字，按下前重读输入框和候选按钮。
    func pick(_ index: Int, completion: @escaping (String) -> Void) {
        guard let snap = current, snap.buttons.indices.contains(index) else { return }
        let prefix = selected?.focus == snap.focus ? selected?.text ?? "" : ""
        if !prefix.isEmpty { awaiting = false }   // 接着选同一次输入剩下的拼音
        invalidateButtons()
        awaiting = true
        let gen = generation
        queue.async { [self] in
            let fresh = Self.read(pid: snap.pid)
            let matches = fresh?.focus == snap.focus && fresh?.titles == snap.titles
                && fresh?.buttons[index] == snap.buttons[index]
            guard DispatchQueue.main.sync(execute: { isCurrent(gen, pid: snap.pid) }) else { return }
            let ok = matches && AXUIElementPerformAction(snap.buttons[index], kAXPressAction as CFString) == .success
            DispatchQueue.main.async { [self] in
                guard isCurrent(gen, pid: snap.pid) else { return }
                guard ok else { refreshSoon(); return }
                let title = snap.titles[index]
                completion(title)
                // completion 会清空旧候选并结束该笔的拼音学习。
                selected = (snap.focus, String((prefix + title).suffix(64)))
                scheduleReads()
            }
        }
    }

    private func readNow(pid: pid_t, generation gen: Int, final: Bool) {
        let expected = selected?.focus
        queue.async { [weak self] in
            var absent = false
            let found = Self.read(pid: pid, onEmpty: { absent = true })
            let confirmed = final && absent && expected != nil &&
                DailyRecorder.nonSecureFocus(pid: pid, site: "candidate.commit") == expected
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                guard self.isCurrent(gen, pid: pid) else { self.clear(); return }
                if let selected = self.selected {
                    if let found {
                        guard found.focus == selected.focus else { self.clear(); return }
                    } else if final {
                        if confirmed { self.awaiting = false }
                        self.invalidateButtons()
                        if confirmed { self.onCommitted?(selected.text) }
                        self.onSettled?()
                        return
                    }
                } else if let old = self.current, old.focus != found?.focus { self.clear(); return }
                let changed = found?.titles != self.current?.titles
                self.current = found
                if changed { self.onChange?(found?.titles ?? []) }
                if found != nil || final { self.onSettled?() }
            }
        }
    }

    /// 前台 App 焦点输入框里选中的文字（读不到返回 nil，如 Chromium 默认不开放）。
    static func selectedText(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused else { return nil }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXSelectedTextAttribute as CFString, &v) == .success else {
            return nil
        }
        return v as? String
    }

    /// 读选中的文字（后台读，结果回到主线程）。
    func readSelectedText(completion: @escaping (String?) -> Void) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { completion(nil); return }
        queue.async {
            let s = Self.selectedText(pid: pid)
            DispatchQueue.main.async { completion(s) }
        }
    }

    /// 在 pid 进程的窗口里找候选列表。
    static func read(pid: pid_t, onEmpty: () -> Void = {}) -> Snapshot? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        guard let windows = children(of: app, attribute: kAXWindowsAttribute) else { return nil }
        for w in windows {
            // 候选窗不是普通窗口；跳过文稿窗口和对话框，少走一大片辅助功能树。
            let sub = string(of: w, attribute: kAXSubroleAttribute)
            if sub == kAXStandardWindowSubrole || sub == kAXDialogSubrole { continue }
            guard let list = findList(in: w, depth: 0) else { continue }
            let buttons = children(of: list, attribute: kAXChildrenAttribute) ?? []
            let titles = buttons.map { string(of: $0, attribute: kAXTitleAttribute) ?? "" }
            guard !titles.isEmpty else { continue }
            guard let focus = DailyRecorder.nonSecureFocus(pid: pid, site: "candidate.focus") else { return nil }
            return Snapshot(pid: pid, titles: titles, focus: focus, buttons: buttons)
        }
        onEmpty()
        return nil
    }

    private static func findList(in el: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth < 4 else { return nil }
        if string(of: el, attribute: kAXIdentifierAttribute) == "InputMethodCandidateList" { return el }
        for c in children(of: el, attribute: kAXChildrenAttribute) ?? [] {
            if let found = findList(in: c, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func children(of el: AXUIElement, attribute: String) -> [AXUIElement]? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &v) == .success else { return nil }
        return v as? [AXUIElement]
    }

    private static func string(of el: AXUIElement, attribute: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attribute as CFString, &v) == .success else { return nil }
        return v as? String
    }
}
