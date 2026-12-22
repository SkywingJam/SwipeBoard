import AppKit
import ApplicationServices

/// 跟着输入框：监听前台 App 的焦点变化（辅助功能的 AXObserver），焦点换到一个能输入文字的元素时通知键盘
/// （弹出、挪到附近）。同一个元素只通知一次：用户在这个输入框里把键盘收起来后，不会被反复弹出。
final class FocusFollower {
    /// 焦点换到了新的可输入元素。参数是它的位置信息。在主线程调用。
    var onFocus: ((FocusReader.Focus) -> Void)?
    /// 焦点离开了可输入的元素（换到不能输入的元素、切到没有焦点元素的 App）。只在之前是可输入元素时通知一次。主线程。
    var onBlur: (() -> Void)?
    /// 调试：每次读到焦点元素的信息（不管能不能输入）。
    var onRead: ((FocusReader.Focus) -> Void)?
    /// 最近一次可输入元素的位置信息（显示键盘时用来直接放到附近）。
    private(set) var current: FocusReader.Focus?
    /// 焦点现在是不是在可输入的元素上（换 App 时保留，用来判断“离开了输入框”）。
    private(set) var editableFocus = false

    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var lastElement: AXUIElement?
    private var activation: NSObjectProtocol?
    private let queue = DispatchQueue(label: "SwipeBoard.FocusFollower")
    /// 每次焦点变化加一，只用最新一次读到的结果。
    private var seq = 0

    /// 每次焦点变化（不管能不能输入、是不是同一个元素）都通知：App 用它重读“焦点是不是密码框”。主线程。
    var onAnyChange: (_ sameField: Bool) -> Void = { _ in }
    /// 让 Chrome 系和 Electron 应用打开辅助功能支持（读得到网页里的输入框，但 VS Code 会提示检测到屏幕阅读器）。
    /// 只在打开“跟着输入框”时设；只用来察觉焦点变化（密码框判断）时不设。
    var enhanced = false {
        didSet { if enhanced, !oldValue, let front = NSWorkspace.shared.frontmostApplication { FocusReader.enableAccessibility(for: front) } }
    }

    var enabled = false {
        didSet {
            guard enabled != oldValue else { return }
            if enabled { start() } else { stop() }
        }
    }

    private func start() {
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.observe(app)
        }
        if let front = NSWorkspace.shared.frontmostApplication { observe(front) }
    }

    private func stop() {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        detach()
        current = nil
        editableFocus = false
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        observedPID = nil
        lastElement = nil
    }

    /// 换成监听这个 App（自己的窗口，如设置窗口，不跟）。
    private func observe(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        // 自己被激活不算换 App：切到拼音时本程序会短暂激活再把焦点还回去（见 switchInputSource），
        // 当成换了 App 的话，还回去时会重读焦点、把键盘重新摆一次（用户看到键盘被“挤”一下）。
        guard pid != observedPID, pid != ProcessInfo.processInfo.processIdentifier else { return }
        detach()
        current = nil
        if enhanced { FocusReader.enableAccessibility(for: app) }
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            Unmanaged<FocusFollower>.fromOpaque(refcon).takeUnretainedValue().focusChanged(element)
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { blurred(); return }
        let appEl = AXUIElementCreateApplication(pid)
        AXObserverAddNotification(obs, appEl, kAXFocusedUIElementChangedNotification as CFString, Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        observedPID = pid
        // 切到这个 App 时它已经有焦点了（如切回正在写的文档）：当成一次焦点变化。
        readFocused(appEl, pid: pid, attempt: 0)
    }

    /// 读 App 现在获得焦点的元素。刚启动的 App 窗口还没出来时读不到，窗口出来时系统也不一定发焦点通知，
    /// 所以读不到时隔 0.3 秒再读，最多 3 次；都读不到算离开了输入框（如 Finder 桌面）。
    private func readFocused(_ appEl: AXUIElement, pid: pid_t, attempt: Int) {
        queue.async { [weak self] in
            var v: CFTypeRef?
            AXCount.call("follow.focused", kAXFocusedUIElementAttribute)
            let ok = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &v) == .success
            let el = ok && v != nil && CFGetTypeID(v!) == AXUIElementGetTypeID() ? (v as! AXUIElement) : nil
            DispatchQueue.main.async {
                guard let self, self.observedPID == pid else { return }
                if let el { self.focusChanged(el); return }
                if attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.readFocused(appEl, pid: pid, attempt: attempt + 1) }
                } else {
                    self.blurred()
                }
            }
        }
    }

    static let suggestionRoles: Set<String> = [kAXStaticTextRole, kAXRowRole, kAXCellRole, kAXMenuItemRole, "AXListItem"]

    private func blurred() {
        current = nil
        guard editableFocus else { return }
        editableFocus = false
        onBlur?()
    }

    /// 焦点变了：在后台读元素的信息（辅助功能调用可能要等目标 App 几十毫秒，不能卡住键盘），读完回主线程。
    private func focusChanged(_ element: AXUIElement) {
        AXCount.event("focusChange")
        let repeated = lastElement.map { CFEqual($0, element) } ?? false
        onAnyChange(repeated)
        if repeated { AXCount.event("focusChange.sameElement"); return }
        lastElement = element
        seq += 1
        let mine = seq
        let pid = observedPID
        queue.async { [weak self] in
            let info = FocusReader.info(of: LiveAXElement(element, site: "follow"))
            DispatchQueue.main.async {
                guard let self, mine == self.seq, pid == self.observedPID else { return }
                self.onRead?(info)
                // 输入框附带的下拉建议（Chrome 系浏览器地址栏打字时焦点会跳到高亮的那条建议上，是 AXStaticText；
                // 自动补全列表的行、菜单项）不算离开输入框：打字还是打进原来的输入框。
                // 2026-11-28 用户反馈：在 Helium 地址栏快速点 www，键盘被当成离开输入框藏起来了。
                if !info.editable, Self.suggestionRoles.contains(info.role) { return }
                guard info.editable else { self.blurred(); return }
                self.editableFocus = true
                self.current = info
                self.onFocus?(info)
            }
        }
    }
}
