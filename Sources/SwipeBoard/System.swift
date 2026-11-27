import AppKit
import Carbon
import SwipeCore

/// 用模拟按键把字送进当前 App。需要“辅助功能”权限。
final class EventTextSink: TextSink {
    private let source = CGEventSource(stateID: .privateState)

    func insert(_ text: String) {
        for ch in text {
            if ch == "\n" { pressReturn(); continue }
            let units = Array(String(ch).utf16)
            post(keyCode: 0, unicode: units)
        }
    }

    func deleteBackward(_ count: Int) {
        for _ in 0..<count { post(keyCode: CGKeyCode(kVK_Delete), unicode: nil) }
    }

    func pressReturn() {
        post(keyCode: CGKeyCode(kVK_Return), unicode: nil)
    }

    private func post(keyCode: CGKeyCode, unicode: [UniChar]?) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { continue }
            // 清掉修饰键，避免按着快捷键时打出 ⌃⌥ 组合。
            e.flags = []
            if let u = unicode {
                u.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: $0.baseAddress) }
            }
            e.post(tap: .cghidEventTap)
        }
    }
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

/// 键盘显示期间切到英文键盘布局，收起时恢复。
/// 原因：当前输入法是中文拼音时，模拟按键会先进拼音输入法，打不出英文。
final class InputSourceGuard {
    private var saved: TISInputSource?

    func switchToASCII() {
        let current = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()
        if sourceID(current) != sourceID(ascii) {
            saved = current
            TISSelectInputSource(ascii)
        }
    }

    func restore() {
        if let saved { TISSelectInputSource(saved) }
        saved = nil
    }

    private func sourceID(_ s: TISInputSource) -> String? {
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

    func dragBegin(resize: Bool, at mouse: CGPoint) {
        drag = (resize, mouse, frame)
    }

    /// 移动：跟着鼠标走。缩放：底边和中心不动，向右或向上拖变大，长宽比例不变。
    func dragUpdate(to mouse: CGPoint) {
        guard let d = drag, let vf = screen?.visibleFrame else { return }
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
        }
        f.origin.x = min(max(f.origin.x, vf.minX), vf.maxX - f.width)
        f.origin.y = min(max(f.origin.y, vf.minY), vf.maxY - f.height)
        setFrame(f.integral, display: true)
    }

    func dragEnd() {
        drag = nil
        guard let vf = screen?.visibleFrame else { return }
        placement = Self.placement(for: frame, in: vf)
        placement.save()
    }
}
