import AppKit
import ApplicationServices

/// 监视前台 App 是否全屏（如全屏看视频）。变化时在主线程回调。
///
/// 判断方法：前台 App 的焦点窗口的 AXFullScreen 属性（需要辅助功能权限，已有）。
/// 只在事件发生时检查，不定时查询（省电）：AXFullScreen 只对系统原生全屏有效，而原生全屏的进入、退出
/// 都会切换桌面。所以在切换桌面、切换 App、唤醒后各查两次（0.8 秒、2 秒：全屏动画长短不一），
/// 查询超时（App 无响应）时隔 1 秒重试 3 次，之后每 5 秒补查一次，直到查出确定的结果。
/// 辅助功能查询放在后台队列，避免前台是本程序时卡住主线程。
final class FullscreenWatcher {
    var onChange: ((Bool) -> Void)?
    private(set) var isFullscreen = false
    private let queue = DispatchQueue(label: "SwipeBoard.Fullscreen")
    private var observers: [NSObjectProtocol] = []
    /// 已经排了一次 5 秒后的补查（同一时间只留一个）。
    private var slowRetryScheduled = false

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // 全屏动画要一会儿，稍等再查；动画长短不一，过一会儿再查一次。
                for delay in [0.8, 2.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.check() } }
            })
        }
        check()
    }

    func check(retries: Int = 3) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        let isSelf = pid == ProcessInfo.processInfo.processIdentifier
        queue.async { [weak self] in
            let full = isSelf ? false : Self.focusedWindowIsFullscreen(pid: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                // 查询没完成（超时）：保持原状态，过 1 秒重试。
                guard let full else {
                    // 重试用完还查不出来（App 一直没响应）：之后每 5 秒再查一次，直到查出确定的结果，
                    // 免得它恢复响应后、没有新事件时一直停在旧状态。
                    if retries > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.check(retries: retries - 1) }
                    } else if !self.slowRetryScheduled {
                        self.slowRetryScheduled = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.slowRetryScheduled = false; self.check(retries: 0) }
                    }
                    return
                }
                // 查询期间前台换了 App：结果已经过时，换 App 的事件会再查。
                guard full != self.isFullscreen,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.isFullscreen = full
                self.onChange?(full)
            }
        }
    }

    /// 前台 App 的焦点窗口是否全屏。没有焦点窗口、窗口没有这个属性算不是全屏；
    /// 查询没完成（App 无响应、超时）返回 nil。
    static func focusedWindowIsFullscreen(pid: pid_t) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var w: CFTypeRef?
        AXCount.call("fullscreen", kAXFocusedWindowAttribute)
        let e1 = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &w)
        if e1 == .cannotComplete { return nil }
        guard e1 == .success, let w else { return false }
        var v: CFTypeRef?
        AXCount.call("fullscreen", "AXFullScreen")
        let e2 = AXUIElementCopyAttributeValue(w as! AXUIElement, "AXFullScreen" as CFString, &v)
        if e2 == .cannotComplete { return nil }
        guard e2 == .success else { return false }
        return (v as? Bool) ?? false
    }
}
