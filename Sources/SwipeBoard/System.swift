import AppKit
import Carbon
import SwipeCore

/// 用模拟按键把字送进当前 App。需要“辅助功能”权限。
///
/// ASCII 字符按美式键盘的真实键码发送（需要时带 Shift），这样系统拼音输入法能正常接收；
/// 其他字符用 Unicode 字符串发送。键盘显示时系统输入法已切成 ABC 或拼音，键位都是美式。
final class EventTextSink: TextSink {
    private let source = CGEventSource(stateID: .privateState)

    func insert(_ text: String) {
        for ch in text {
            if ch == "\n" { pressReturn(); continue }
            if let (code, shift) = Self.keyCode(for: ch) {
                post(keyCode: code, shift: shift, unicode: nil)
            } else {
                post(keyCode: 0, shift: false, unicode: Array(String(ch).utf16))
            }
        }
    }

    func deleteBackward(_ count: Int) {
        for _ in 0..<count { post(keyCode: CGKeyCode(kVK_Delete), shift: false, unicode: nil) }
    }

    func pressReturn() {
        post(keyCode: CGKeyCode(kVK_Return), shift: false, unicode: nil)
    }

    func moveCursor(by steps: Int) {
        let code = CGKeyCode(steps < 0 ? kVK_LeftArrow : kVK_RightArrow)
        for _ in 0..<abs(steps) { post(keyCode: code, shift: false, unicode: nil) }
    }

    /// 先用 ⌥⇧← 往回选中 count 个词，再删一次。这样整个删除是一步操作，⌘Z 一次就能全部恢复
    /// （逐个按 ⌥⌫ 的话，TextEdit 里每个词是单独一步撤销，2026-11-28 实测）。
    func deleteWords(_ count: Int) {
        extendSelectionByWords(count)
        deleteSelection()
    }

    /// ⌥⇧← 往回多选一个词，⌥⇧→ 少选一个词（选区的另一端固定在原来的光标处）。
    func extendSelectionByWords(_ delta: Int) {
        let code = CGKeyCode(delta > 0 ? kVK_LeftArrow : kVK_RightArrow)
        for _ in 0..<abs(delta) { post(keyCode: code, flags: [.maskAlternate, .maskShift]) }
    }

    /// → 键：有选区时取消选区，光标落在选区末尾（滑动删词时就是原来的光标处）。
    func collapseSelection() {
        post(keyCode: CGKeyCode(kVK_RightArrow), flags: [])
    }

    func deleteSelection() {
        post(keyCode: CGKeyCode(kVK_Delete), flags: [])
    }

    func undo() {
        post(keyCode: CGKeyCode(kVK_ANSI_Z), flags: .maskCommand)
    }

    private func post(keyCode: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        }
    }

    private func post(keyCode: CGKeyCode, shift: Bool, unicode: [UniChar]?) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            // 只保留需要的 Shift，避免按着快捷键时打出 ⌃⌥ 组合。
            e.flags = shift ? .maskShift : []
            if let u = unicode {
                u.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: $0.baseAddress) }
            }
            e.post(tap: .cghidEventTap)
        }
    }

    /// 美式键盘（ANSI）上的键码。
    static func keyCode(for ch: Character) -> (CGKeyCode, Bool)? {
        if ch.isUppercase, let lower = ch.lowercased().first, let base = plain[lower] { return (base, true) }
        if let code = plain[ch] { return (code, false) }
        if let code = shifted[ch] { return (code, true) }
        return nil
    }

    private static let plain: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "`": 50, " ": 49,
    ]

    private static let shifted: [Character: CGKeyCode] = [
        "!": 18, "@": 19, "#": 20, "$": 21, "%": 23, "^": 22, "&": 26, "*": 28, "(": 25, ")": 29,
        "_": 27, "+": 24, "{": 33, "}": 30, "|": 42, ":": 41, "\"": 39, "<": 43, ">": 47, "?": 44, "~": 50,
    ]
}

/// 全局快捷键（Carbon），不需要额外权限。
final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue().action()
            return noErr
        }, 1, &spec, me, &handler)
        guard status == noErr else { return nil }
        let id = EventHotKeyID(signature: OSType(0x5357_4250), id: 1) // "SWBP"
        guard RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr else { return nil }
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

/// 键盘显示期间按当前语言切换系统输入法，收起时恢复原来的。
/// 英文用 ABC 等英文布局：中文输入法下模拟按键会先进拼音输入框。
/// 中文用系统自带的“拼音 - 简体”，由它把拼音转成汉字。
final class InputSourceGuard {
    static let pinyinID = "com.apple.inputmethod.SCIM.ITABC"

    private var saved: TISInputSource?

    /// 切到对应语言的输入法。返回 false 表示没找到（比如没启用系统拼音）。
    @discardableResult
    func activate(for kind: Language.Kind) -> Bool {
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let target: TISInputSource?
        switch kind {
        case .english: target = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()
        case .pinyin: target = Self.enabledSource(id: Self.pinyinID)
        }
        guard let target else { return false }
        if Self.sourceID(current) != Self.sourceID(target) {
            if saved == nil { saved = current }
            TISSelectInputSource(target)
        }
        return true
    }

    func restore() {
        if let saved { TISSelectInputSource(saved) }
        saved = nil
    }

    static var pinyinAvailable: Bool { enabledSource(id: pinyinID) != nil }

    private static func enabledSource(id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else { return nil }
        return list.first
    }

    private static func sourceID(_ s: TISInputSource) -> String? {
        guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    }
}

/// 不抢焦点的浮动面板：点它时光标仍留在原来的 App。
final class KeyboardPanel: NSPanel {
    init(view: NSView) {
        super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // MARK: - 位置和大小

    /// 位置和大小，按所在屏幕可用区域的比例保存，换到分辨率不同的屏幕（如电视）也适用。
    struct Placement: Codable, Equatable {
        /// 宽度占屏幕宽度的比例。
        var width: Double = 0.62
        /// 中心点的横向位置（0 左，1 右）。
        var centerX: Double = 0.5
        /// 底边离屏幕底部的距离占屏幕高度的比例。
        var bottom: Double = 0.02

        static let defaultsKey = "panelPlacement"
        static let minWidthPoints: CGFloat = 420
        static let presets: [(String, Double)] = [("小", 0.4), ("中", 0.5), ("大", 0.62), ("特大", 0.8)]

        static func load() -> Placement {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let p = try? JSONDecoder().decode(Placement.self, from: data) else { return Placement() }
            return p
        }

        func save() {
            if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
        }
    }

    private(set) var placement = Placement.load()
    private var drag: (resize: Bool, mouse: CGPoint, frame: CGRect)?

    private var currentVisibleFrame: CGRect? {
        let mouse = NSEvent.mouseLocation
        let screen = isVisible ? self.screen : (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)
        return (screen ?? NSScreen.main)?.visibleFrame
    }

    /// 按保存的比例，放到鼠标所在的屏幕上（已显示时放在当前屏幕）。
    func placeOnCurrentScreen() {
        guard let vf = currentVisibleFrame else { return }
        setFrame(Self.frame(for: placement, in: vf), display: true)
    }

    func setPlacement(_ p: Placement) {
        placement = p
        placement.save()
        placeOnCurrentScreen()
    }

    static func frame(for p: Placement, in vf: CGRect) -> CGRect {
        let w = min(max(CGFloat(p.width) * vf.width, Placement.minWidthPoints), vf.width).rounded()
        let h = min(KeyboardView.height(forWidth: w), vf.height).rounded()
        var x = vf.minX + CGFloat(p.centerX) * vf.width - w / 2
        var y = vf.minY + CGFloat(p.bottom) * vf.height
        x = min(max(x, vf.minX), vf.maxX - w)
        y = min(max(y, vf.minY), vf.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h).integral
    }

    static func placement(for f: CGRect, in vf: CGRect) -> Placement {
        Placement(width: Double(f.width / vf.width),
                  centerX: Double((f.midX - vf.minX) / vf.width),
                  bottom: Double((f.minY - vf.minY) / vf.height))
    }

    enum Edge { case left, right }
    /// 收起成贴边小图标时调用。参数是边和当时键盘的高度（中心 y）。
    var onDock: ((Edge, CGFloat) -> Void)?

    /// 移动时最近的鼠标位置和时间（秒），用来算最后一次移动的速度，判断是不是“甩出去”。
    private var recent: [(p: CGPoint, t: TimeInterval)] = []
    /// 最近一次判断甩出去时的速度和拖动距离（调试开关 --probe-fling 用）。
    private(set) var lastRelease: (v: CGVector, moved: CGFloat)?
    /// 甩出去的速度门槛（pt/秒）和最短拖动距离。
    static let flingSpeed: CGFloat = 1500
    static let flingMinDistance: CGFloat = 40
    /// 移动停下多久后检查是不是甩出去（不等松手：三指拖移抬手后系统要再等近 1 秒才算松手）。
    static let flingSettle: TimeInterval = 0.08
    /// 停下多久以内松手还算甩（更久就当成拖到这里停住了）。
    static let flingMaxHold: TimeInterval = 1.2
    private var flingCheck: DispatchWorkItem?

    func dragBegin(resize: Bool, at mouse: CGPoint) {
        drag = (resize, mouse, frame)
        recent = [(mouse, ProcessInfo.processInfo.systemUptime)]
        flingCheck?.cancel()
    }

    /// 移动：跟着鼠标走。缩放：底边和中心不动，向右或向上拖变大，长宽比例不变。
    /// 移动时拖过屏幕左右边缘（超出自身宽度的 1/4）立刻收起，不等松手，也不显示半透明（用户要求）。
    func dragUpdate(to mouse: CGPoint, time: TimeInterval) {
        guard let d = drag, let vf = screen?.visibleFrame else { return }
        recent.append((mouse, time))
        if recent.count > 12 { recent.removeFirst(recent.count - 12) }
        let dx = mouse.x - d.mouse.x, dy = mouse.y - d.mouse.y
        var f = d.frame
        if d.resize {
            let grow = 2 * dx + dy * (d.frame.width / d.frame.height)
            let w = min(max(d.frame.width + grow, Placement.minWidthPoints), vf.width)
            let h = KeyboardView.height(forWidth: w)
            f = CGRect(x: d.frame.midX - w / 2, y: d.frame.minY, width: w, height: h)
        } else {
            f.origin.x += dx
            f.origin.y += dy
            if f.minX < vf.minX - f.width / 4 { dockNow(.left); return }
            if f.maxX > vf.maxX + f.width / 4 { dockNow(.right); return }
            // 停下 flingSettle 秒后看停下前那一下是不是快速横甩。
            flingCheck?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.checkFling(now: time + Self.flingSettle) }
            flingCheck = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.flingSettle, execute: item)
        }
        f.origin.x = min(max(f.origin.x, vf.minX), vf.maxX - f.width)
        f.origin.y = min(max(f.origin.y, vf.minY), vf.maxY - f.height)
        setFrame(f.integral, display: true)
    }

    /// 最后一次移动前约 80 毫秒内的平均速度（pt/秒）。看的是“移动时”的速度，不是松手时的。
    private func lastMoveVelocity() -> CGVector {
        guard let last = recent.last else { return .zero }
        let window = recent.filter { last.t - $0.t <= 0.08 }
        guard let first = window.first, last.t - first.t > 0.005 else { return .zero }
        let dt = CGFloat(last.t - first.t)
        return CGVector(dx: (last.p.x - first.p.x) / dt, dy: (last.p.y - first.p.y) / dt)
    }

    /// 是不是甩出去：停下前那一下横向够快、主要是横向、整次拖得够远、停下没太久。是的话返回方向。
    private func flingEdge(now: TimeInterval) -> Edge? {
        guard let d = drag, !d.resize, let last = recent.last, now - last.t <= Self.flingMaxHold else { return nil }
        let v = lastMoveVelocity()
        let moved = hypot(last.p.x - d.mouse.x, last.p.y - d.mouse.y)
        lastRelease = (v, moved)
        guard abs(v.dx) > Self.flingSpeed, abs(v.dx) > 2 * abs(v.dy), moved > Self.flingMinDistance else { return nil }
        return v.dx < 0 ? .left : .right
    }

    private func checkFling(now: TimeInterval) {
        if let edge = flingEdge(now: now) { dockNow(edge) }
    }

    /// 收起：位置回到拖动前（展开时用），不保存这次拖动；之后的拖动事件和松手都忽略。
    private func dockNow(_ edge: Edge) {
        guard let start = drag?.frame else { return }
        flingCheck?.cancel()
        drag = nil
        let y = frame.midY
        setFrame(start, display: false)
        onDock?(edge, y)
    }

    func dragEnd(at mouse: CGPoint, time: TimeInterval) {
        flingCheck?.cancel()
        guard let d = drag else { return }   // 已经收起了
        if !d.resize, let edge = flingEdge(now: time) {
            dockNow(edge)
            return
        }
        drag = nil
        guard let vf = screen?.visibleFrame else { return }
        placement = Self.placement(for: frame, in: vf)
        placement.save()
    }
}
