import AppKit
import ApplicationServices

/// 跟着输入框：监听前台 App 的焦点变化（辅助功能的 AXObserver），焦点换到一个能输入文字的元素时通知键盘
/// （弹出、挪到附近）。同一个元素只通知一次：用户在这个输入框里把键盘收起来后，不会被反复弹出。
final class FocusFollower {
    /// 焦点换到了新的可输入元素。参数是它的位置信息。在主线程调用。
    var onFocus: ((FocusReader.Focus) -> Void)?
    /// 最近一次可输入元素的位置信息（显示键盘时用来直接放到附近）。
    private(set) var current: FocusReader.Focus?

    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var lastElement: AXUIElement?
    private var activation: NSObjectProtocol?
    private let queue = DispatchQueue(label: "SwipeBoard.FocusFollower")
    /// 每次焦点变化加一，只用最新一次读到的结果。
    private var seq = 0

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
        FocusReader.enableAccessibility(for: app)
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            Unmanaged<FocusFollower>.fromOpaque(refcon).takeUnretainedValue().focusChanged(element)
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXObserverAddNotification(obs, appEl, kAXFocusedUIElementChangedNotification as CFString, Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        observedPID = pid
        // 切到这个 App 时它已经有焦点了（如切回正在写的文档）：当成一次焦点变化。
        queue.async { [weak self] in
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &v) == .success,
                  let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return }
            let el = v as! AXUIElement
            DispatchQueue.main.async { self?.focusChanged(el) }
        }
    }

    /// 焦点变了：在后台读元素的信息（辅助功能调用可能要等目标 App 几十毫秒，不能卡住键盘），读完回主线程。
    private func focusChanged(_ element: AXUIElement) {
        if let last = lastElement, CFEqual(last, element) { return }
        lastElement = element
        seq += 1
        let mine = seq
        let pid = observedPID
        queue.async { [weak self] in
            let info = FocusReader.info(of: element)
            DispatchQueue.main.async {
                guard let self, mine == self.seq, pid == self.observedPID else { return }
                guard info.editable else { self.current = nil; return }
                self.current = info
                self.onFocus?(info)
            }
        }
    }
}
