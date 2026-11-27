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

    /// 放在鼠标所在屏幕的底部居中，宽度占屏幕 62%。
    func placeOnCurrentScreen() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        let w = (vf.width * 0.62).rounded()
        let h = KeyboardView.height(forWidth: w).rounded()
        setFrame(CGRect(x: vf.midX - w / 2, y: vf.minY + 24, width: w, height: h), display: true)
    }
}
