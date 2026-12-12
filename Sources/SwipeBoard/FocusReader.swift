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

    /// 读前台 App 获得焦点的元素（--probe-focus 用）。光标不管能不能输入都读，方便对照。
    static func focused(pid: pid_t) -> (focus: Focus, legacy: Focus)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        AXCount.call("probe", kAXFocusedUIElementAttribute)
        guard let el: AXUIElement = attribute(app, kAXFocusedUIElementAttribute) else { return nil }
        let live = LiveAXElement(el, site: "probe")
        return (info(of: live, caretAlways: true), legacyInfo(of: live))
    }

    /// 一次批量读的属性：角色、选区、位置、大小（一次跨进程调用）。
    static let batch = [kAXRoleAttribute, kAXSelectedTextRangeAttribute, kAXPositionAttribute, kAXSizeAttribute]

    /// 元素的信息。跨进程调用尽量少（2026-12-12）：
    /// - 角色、选区、位置、大小一次批量读（以前分 5 次，选区读两遍）；批量读整个失败时退回一个个读。
    /// - “值能不能改”只在角色本身判断不了（不是文本类、不是静态文字、有选区）时才问。
    /// - 光标位置（1–3 次调用）只在能输入时才读：不能输入的元素，跟着输入框只看角色（下拉建议）和能不能输入，用不到光标。
    ///   `caretAlways` 为 true（--probe-focus）时照旧都读。
    /// 判断结果和 `legacyInfo`（以前的读法）一样，`--check-logic` 用假的元素逐项对照。
    static func info(of el: AXElementReading, caretAlways: Bool = false) -> Focus {
        let v: [CFTypeRef?]
        if let all = el.values(batch), all.count == batch.count { v = all.map(present) } else { v = batch.map { el.value($0) } }
        let role = (v[0] as? String) ?? "?"
        let hasRange = v[1]
        // 静态文字不算（Chrome 系浏览器打地址栏时，焦点会在地址栏和下拉列表里高亮的那条建议之间来回跳，
        // 那条建议是 AXStaticText，却报自己值可改、有选区；算进来的话键盘会跟着上下跳，2026-11-28 用户录屏）。
        let editable = textRoles.contains(role) || (role != kAXStaticTextRole && hasRange != nil && el.isSettable(kAXValueAttribute))
        let caret = editable || caretAlways ? caret(range: hasRange, of: el) : nil
        return Focus(field: frame(position: v[2], size: v[3]), caret: caret, role: role, editable: editable)
    }

    /// 以前的读法（每个属性单独读，2026-12-12 之前）：`--check-logic` 和 `--probe-focus` 用来对照 `info` 的结果。
    static func legacyInfo(of el: AXElementReading) -> Focus {
        let role = (el.value(kAXRoleAttribute) as? String) ?? "?"
        let valueSettable = el.isSettable(kAXValueAttribute)
        let hasRange = el.value(kAXSelectedTextRangeAttribute)
        let editable = textRoles.contains(role) || (role != kAXStaticTextRole && valueSettable && hasRange != nil)
        let position = el.value(kAXPositionAttribute)
        let size = position == nil ? nil : el.value(kAXSizeAttribute)
        return Focus(field: frame(position: position, size: size), caret: caret(range: el.value(kAXSelectedTextRangeAttribute), of: el),
                     role: role, editable: editable)
    }

    /// 批量读里单个属性读不到时，那一格是 AXError 类型的 AXValue（或 kCFNull），当成读不到。
    /// 不换掉的话“有选区”会被当成有（那一格不是空的）。
    static func present(_ v: CFTypeRef) -> CFTypeRef? {
        if CFGetTypeID(v) == CFNullGetTypeID() { return nil }
        if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
        return v
    }

    /// 元素的范围，转成 Cocoa 屏幕坐标。
    static func frame(position: CFTypeRef?, size: CFTypeRef?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return cocoa(CGRect(origin: p, size: s))
    }

    /// 光标所在的位置：选区的范围；选区为空时，有的 App 给 0 宽的框、有的给全 0，这时试光标前一个字。
    static func caret(range rangeV: CFTypeRef?, of el: AXElementReading) -> CGRect? {
        guard let rangeV, CFGetTypeID(rangeV) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeV as! AXValue, .cfRange, &range) else { return nil }
        func bounds(_ r: CFRange) -> CGRect? {
            var r = r
            guard let arg = AXValueCreate(.cfRange, &r),
                  let v = el.value(kAXBoundsForRangeParameterizedAttribute, parameter: arg), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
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

    private static func attribute<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
}

extension FocusReader.Focus: Equatable {}

/// 读一个元素的辅助功能接口。正式运行时是 `LiveAXElement`（每个方法一次跨进程调用），`--check-logic` 换成假的（FocusChecks）。
protocol AXElementReading {
    /// 读一个属性，读不到（任何错误）返回 nil。
    func value(_ attribute: String) -> CFTypeRef?
    /// 一次读几个属性。整个调用失败返回 nil；单个属性读不到时那一格原样返回（AXError 类型的 AXValue），由调用方处理。
    func values(_ attributes: [String]) -> [CFTypeRef]?
    /// 这个属性能不能改；出错算不能。
    func isSettable(_ attribute: String) -> Bool
    /// 带参数的属性（按范围取位置），读不到返回 nil。
    func value(_ attribute: String, parameter: CFTypeRef) -> CFTypeRef?
}

/// 真的辅助功能元素。每次调用都记进 AXCount（来源 site）。
struct LiveAXElement: AXElementReading {
    let element: AXUIElement
    let site: String

    init(_ element: AXUIElement, site: String) {
        self.element = element
        self.site = site
        AXUIElementSetMessagingTimeout(element, 0.3)
    }

    func value(_ attribute: String) -> CFTypeRef? {
        AXCount.call(site, attribute)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success else { return nil }
        return v
    }

    func values(_ attributes: [String]) -> [CFTypeRef]? {
        AXCount.call(site, "batch")
        var v: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &v) == .success,
              let v else { return nil }
        return v as [AnyObject]
    }

    func isSettable(_ attribute: String) -> Bool {
        AXCount.call(site, "settable")
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }

    func value(_ attribute: String, parameter: CFTypeRef) -> CFTypeRef? {
        AXCount.call(site, "bounds")
        var v: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, attribute as CFString, parameter, &v) == .success else { return nil }
        return v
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
