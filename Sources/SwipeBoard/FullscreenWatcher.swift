import AppKit
import ApplicationServices

/// 监视前台 App 是否全屏（如全屏看视频）。变化时在主线程回调。
///
/// 判断方法：前台 App 的焦点窗口的 AXFullScreen 属性（需要辅助功能权限，已有）。
/// 在切换桌面（进入全屏会新开一个桌面）、切换 App 时检查，另外每 1.5 秒兜底检查一次。
/// 辅助功能查询放在后台队列，避免前台是本程序时卡住主线程。
final class FullscreenWatcher {
    var onChange: ((Bool) -> Void)?
    private(set) var isFullscreen = false
    private let queue = DispatchQueue(label: "SwipeBoard.Fullscreen")
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // 全屏动画要一会儿，稍等再查。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self?.check() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.check() }
        check()
    }

    func check() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        let isSelf = pid == ProcessInfo.processInfo.processIdentifier
        queue.async { [weak self] in
            let full = isSelf ? false : Self.focusedWindowIsFullscreen(pid: pid)
            DispatchQueue.main.async {
                guard let self, full != self.isFullscreen else { return }
                self.isFullscreen = full
                self.onChange?(full)
            }
        }
    }

    static func focusedWindowIsFullscreen(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var w: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &w) == .success, let w else {
            return false
        }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w as! AXUIElement, "AXFullScreen" as CFString, &v) == .success else {
            return false
        }
        return (v as? Bool) ?? false
    }
}
