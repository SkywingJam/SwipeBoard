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
        fileprivate let buttons: [AXUIElement]
        /// 调试用（探测工具选第 1 个候选）。
        var firstButton: AXUIElement? { buttons.first }
    }

    private let queue = DispatchQueue(label: "SwipeBoard.SystemCandidates")
    private var generation = 0
    private var currentGeneration = 0
    private(set) var current: Snapshot?

    /// 候选变化时在主线程调用。
    var onChange: (([String]) -> Void)?

    /// 输入之后调用：隔一小段时间读两次（输入法更新候选窗有延迟）。
    func refreshSoon() {
        generation += 1
        let gen = generation
        for delay in [0.06, 0.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, gen == self.generation else { return }
                self.readNow(generation: gen)
            }
        }
    }

    func clear() {
        generation += 1
        if current != nil {
            current = nil
            onChange?([])
        }
    }

    /// 已显示的旧候选在新一轮读取完成前仍可点击，但不能用它推断新一轮的整词。
    func pick(_ index: Int, completion: @escaping (Bool, String?) -> Void) {
        guard let snap = current, snap.buttons.indices.contains(index) else { completion(false, nil); return }
        let button = snap.buttons[index]
        let fresh = currentGeneration == generation && snap.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier
        queue.async {
            let ok = AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            DispatchQueue.main.async {
                let sameApp = snap.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier
                completion(ok, ok && fresh && sameApp ? snap.titles[index] : nil)
            }
        }
    }

    private func readNow(generation gen: Int) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        queue.async { [weak self] in
            let found = Self.read(pid: pid)
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.currentGeneration = gen
                let titles = found?.titles ?? []
                if titles != (self.current?.titles ?? []) || (found == nil) != (self.current == nil) {
                    self.current = found
                    self.onChange?(titles)
                } else {
                    self.current = found
                }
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
    static func read(pid: pid_t) -> Snapshot? {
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
            return Snapshot(pid: pid, titles: titles, buttons: buttons)
        }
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
