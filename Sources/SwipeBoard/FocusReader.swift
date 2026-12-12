import AppKit
import ApplicationServices

/// 读前台 App 里获得焦点的输入框：它在屏幕上的位置和大小、光标所在行的位置（辅助功能）。
/// 给“跟着输入框走”用：键盘弹到输入框附近。各类 App 读到的准不准见 docs/status.md。
enum FocusReader {
    struct Focus {
        /// 输入框的范围（Cocoa 屏幕坐标，原点在主屏左下角）。
        var field: CGRect?
        /// 光标（或选区）所在的位置，读不到时为 nil。
        var caret: CGRect?
        var role: String
        /// 是不是能输入文字的元素（文本框、文本区域、网页里可编辑的元素）。
        var editable: Bool
    }

    static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"]

    /// Chrome 系和 Electron 应用默认不建辅助功能树，要先告诉它们“有辅助工具在用”，否则读不到网页里的输入框。
    /// Electron 认 `AXManualAccessibility`；Chrome 系浏览器还要 `AXEnhancedUserInterface`（这个开关会让一些窗口管理工具的
    /// 动画变卡，所以只对 Chrome 系设）。每个 pid 只设一次。只在主线程调用。
    private static var enabledPIDs: Set<pid_t> = []
    static func enableAccessibility(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard !enabledPIDs.contains(pid) else { return }
        enabledPIDs.insert(pid)
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if isChromiumBrowser(app) { AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
    }

    /// 包里带“某某 Framework.framework”（Google Chrome Framework、Brave Browser Framework 等），但不是 Electron。
    private static func isChromiumBrowser(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL?.appendingPathComponent("Contents/Frameworks"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
        return !names.contains("Electron Framework.framework") && names.contains { $0.hasSuffix(" Framework.framework") }
    }

    static func focused(pid: pid_t) -> Focus? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let el: AXUIElement = attribute(app, kAXFocusedUIElementAttribute, site: "probe") else { return nil }
        return info(of: el, site: "probe")
    }

    static func info(of el: AXUIElement, site: String = "follow") -> Focus {
        AXUIElementSetMessagingTimeout(el, 0.3)
        let role: String = attribute(el, kAXRoleAttribute, site: site) ?? "?"
        var settable = DarwinBoolean(false)
        AXCount.call(site, "settable")
        let valueSettable = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
        let hasRange: CFTypeRef? = attribute(el, kAXSelectedTextRangeAttribute, site: site)
        // 静态文字不算（Chrome 系浏览器打地址栏时，焦点会在地址栏和下拉列表里高亮的那条建议之间来回跳，
        // 那条建议是 AXStaticText，却报自己值可改、有选区；算进来的话键盘会跟着上下跳，2026-11-28 用户录屏）。
        let editable = textRoles.contains(role) || (role != kAXStaticTextRole && valueSettable && hasRange != nil)
        return Focus(field: frame(of: el, site: site), caret: caret(of: el, site: site), role: role, editable: editable)
    }

    /// 元素的范围，转成 Cocoa 屏幕坐标。
    static func frame(of el: AXUIElement, site: String) -> CGRect? {
        guard let posV: AXValue = attribute(el, kAXPositionAttribute, site: site), let sizeV: AXValue = attribute(el, kAXSizeAttribute, site: site),
              CFGetTypeID(posV) == AXValueGetTypeID(), CFGetTypeID(sizeV) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(posV, .cgPoint, &p), AXValueGetValue(sizeV, .cgSize, &s) else { return nil }
        return cocoa(CGRect(origin: p, size: s))
    }

    /// 光标所在的位置：选区的范围；选区为空时，有的 App 给 0 宽的框、有的给全 0，这时试光标前一个字。
    static func caret(of el: AXUIElement, site: String) -> CGRect? {
        guard let rangeV: AXValue = attribute(el, kAXSelectedTextRangeAttribute, site: site), CFGetTypeID(rangeV) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeV, .cfRange, &range) else { return nil }
        func bounds(_ r: CFRange) -> CGRect? {
            var r = r
            guard let arg = AXValueCreate(.cfRange, &r) else { return nil }
            var v: CFTypeRef?
            AXCount.call(site, "bounds")
            guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, arg, &v) == .success,
                  let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
            var rect = CGRect.zero
            guard AXValueGetValue(v as! AXValue, .cgRect, &rect), rect.height > 0, rect != .zero else { return nil }
            return cocoa(rect)
        }
        if let r = bounds(range) { return r }
        if range.location > 0, let r = bounds(CFRange(location: range.location - 1, length: 1)) {
            return CGRect(x: r.maxX, y: r.minY, width: 1, height: r.height)
        }
        return bounds(CFRange(location: range.location, length: 1)).map { CGRect(x: $0.minX, y: $0.minY, width: 1, height: $0.height) }
    }

    /// 辅助功能的坐标原点在主屏左上角、y 向下；转成 Cocoa 的（原点在主屏左下角、y 向上）。
    static func cocoa(_ r: CGRect) -> CGRect {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    private static func attribute<T>(_ el: AXUIElement, _ name: String, site: String) -> T? {
        AXCount.call(site, name)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
}

extension FocusReader.Focus {
    /// 键盘该躲开的位置：输入框不大时躲开整个输入框（多行的也不盖住后面几行）；输入框太大（如整篇文档）时只躲开光标；
    /// 都不行返回 nil（如 Chrome 把整个网页区域报成焦点，又没有光标）。
    /// “不大”：不超过所在屏幕可用高度的 1/3。
    func target(in vf: CGRect) -> CGRect? {
        if let field, field.height <= vf.height / 3 { return field }
        return caret
    }
}
