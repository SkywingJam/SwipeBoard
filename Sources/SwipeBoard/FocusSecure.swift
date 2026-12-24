import Foundation

/// 焦点是不是密码框：学用词前要知道（密码框里不学、不用个人词库）。结果只在打字时用（`InputController.canLearn`），
/// 只有明确是 false 才学；nil（不知道）和 true 一样不学。
///
/// 读它是两次跨进程辅助功能调用（焦点元素、子角色）。以前每次焦点变化、点鼠标、换 App 都读，键盘隐藏时也读。
/// 现在（2026-12-12）：每次都照旧先作废（nil），但只在键盘显示着时才读；键盘隐藏时不读，留着 nil。
/// 为什么不影响判断：隐藏时不会打字，用不到这个结果；显示键盘时（`apply`，窗口出来之前）一定重读，
/// 那一刻以前也是先作废再读。所以键盘显示着的任何时刻，值和以前一样。
/// 隐藏时：收起键盘本身不作废，收起前读到的结果（或收起时还在读、之后才回来的结果）会留着，这和以前一样；
/// 收起后再有焦点变化、点鼠标、换 App 就作废成 nil，以前这时会读到新值。所以任何时刻现在是 false，以前也是 false（FocusChecks 第 4 组逐步对照）。
/// `--check-logic`（FocusChecks）用假的读取逐步对照以前的做法。
final class FocusSecureTracker {
    enum Trigger: String {
        /// 要显示键盘（窗口出来之前）：一定读。
        case keyboardShown
        /// 启动、焦点变化、点鼠标、换 App：键盘显示着才读。
        case startup, focusChange, click, appActivated
    }

    /// nil：不知道（刚作废、正在读、键盘隐藏期间作废过）。
    private(set) var value: Bool?
    private var seq = 0
    var keyboardVisible: () -> Bool = { false }
    var frontPID: () -> pid_t? = { nil }
    var selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    /// 在后台读这个 App 的焦点是不是密码框，读完在主线程调用 done。
    var query: (pid_t, @escaping (Bool) -> Void) -> Void = { _, _ in }
    /// 每次作废都调用（撤下个人候选、作废在途的个人识别）。
    var onInvalidate: (_ sameField: Bool) -> Void = { _ in }
    /// 刚确认不是密码框时调用（放回作废时撤下的句子联想）。
    var onConfirmed: () -> Void = {}
    /// 什么时候要读。检查里换成“总是读”，当作以前的做法对照。
    var shouldRead: (Trigger, Bool) -> Bool = FocusSecureTracker.shouldRead(_:keyboardVisible:)

    static func shouldRead(_ trigger: Trigger, keyboardVisible: Bool) -> Bool {
        trigger == .keyboardShown || keyboardVisible
    }

    func refresh(_ trigger: Trigger, sameField: Bool = false) {
        AXCount.event("secureRefresh")
        value = nil
        // 相同 AX 元素的重复通知仍停用个人词库，保留原输入框的选字和联想。
        onInvalidate(sameField)
        seq += 1
        let mine = seq
        guard shouldRead(trigger, keyboardVisible()) else { AXCount.event("secureRefresh.skipped"); return }
        guard let pid = frontPID(), pid != selfPID else { return }
        query(pid) { [weak self] secure in
            guard let self, mine == self.seq else { return }
            self.value = secure
            if !secure { self.onConfirmed() } else if sameField { self.onInvalidate(false) }
        }
    }
}
