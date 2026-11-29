/// 键盘的显示状态，和“跟着输入框”自动弹出、自动收回的规则。纯逻辑，`--check-logic` 测（AppLogicChecks）。
/// 全屏暂时藏起来（suppressedByFullscreen）不在这里，由 AppDelegate 管。
///
/// 用户要求（2026-11-29）：
/// - 用户主动隐藏（快捷键、四指轻点、菜单、键盘上的隐藏按钮）后，点进输入框不再自动弹出，直到用户主动叫出一次
///   （快捷键、四指轻点、菜单、点贴边小图标）。不存盘，重启后恢复自动弹出。离开输入框自动隐藏不算主动隐藏。
/// - 收成贴边小图标时，点进输入框照样弹出；离开输入框后回到小图标，不是完全隐藏。
struct KeyboardVisibility {
    enum Mode { case hidden, shown, docked }

    private(set) var mode: Mode = .hidden
    /// 用户主动隐藏过，还没主动叫出来。
    private(set) var hiddenByUser = false
    /// 跟着输入框自动弹出前的状态（隐藏或贴边小图标）；用户自己操作过就清掉。
    private(set) var autoShownFrom: Mode?

    /// 快捷键、四指轻点、菜单：显示 ↔ 隐藏；收起或被全屏藏起来时展开（forceShow）。
    mutating func userToggle(forceShow: Bool = false) {
        mode = forceShow || mode != .shown ? .shown : .hidden
        hiddenByUser = mode == .hidden
        autoShownFrom = nil
    }

    /// 主动显示（点贴边小图标、测试平台、调试启动参数）。
    mutating func userShow() {
        mode = .shown
        hiddenByUser = false
        autoShownFrom = nil
    }

    /// 键盘上的隐藏按钮。
    mutating func userHide() {
        mode = .hidden
        hiddenByUser = true
        autoShownFrom = nil
    }

    /// 拖出或甩出边缘，收成贴边小图标。
    mutating func dock() {
        mode = .docked
        autoShownFrom = nil
    }

    /// 焦点进了输入框（能定位、没被全屏挡住）。返回是否要弹出键盘。
    mutating func focusEntered(fullscreenBlocks: Bool) -> Bool {
        switch mode {
        case .shown: return false
        case .hidden where hiddenByUser: return false
        case .hidden, .docked:
            if fullscreenBlocks { return false }
            autoShownFrom = mode
            mode = .shown
            return true
        }
    }

    /// 焦点离开输入框、一段时间没回来。返回是否要变（隐藏，或回到贴边小图标）。
    mutating func focusLeft() -> Bool {
        guard mode == .shown else { return false }
        mode = autoShownFrom == .docked ? .docked : .hidden
        autoShownFrom = nil
        return true
    }
}
