import AppKit

/// 键盘收起后贴在屏幕左右边缘的小图标（类似 iOS 的悬浮球）。点一下展开，按住可沿边缘上下拖。
final class DockIconPanel: NSPanel {
    static let size: CGFloat = 64

    private(set) var edge: KeyboardPanel.Edge = .right
    /// 点了图标（不是拖动）。
    var onTap: (() -> Void)?

    init() {
        super.init(contentRect: CGRect(x: 0, y: 0, width: Self.size, height: Self.size),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        contentView = DockIconView(panel: self)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 贴到 screen 的 edge 边，竖直方向以 y 为中心（限制在屏幕内）。
    func dock(on edge: KeyboardPanel.Edge, y: CGFloat, screen: NSScreen?) {
        self.edge = edge
        guard let vf = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let s = Self.size
        let x = edge == .left ? vf.minX + 4 : vf.maxX - s - 4
        let cy = min(max(y, vf.minY + s / 2), vf.maxY - s / 2)
        setFrame(CGRect(x: x, y: cy - s / 2, width: s, height: s), display: true)
        orderFrontRegardless()
    }

    /// 沿边缘上下移动到 y（屏幕坐标）。
    func slide(toY y: CGFloat) {
        guard let vf = screen?.visibleFrame else { return }
        var f = frame
        f.origin.y = min(max(y - f.height / 2, vf.minY), vf.maxY - f.height)
        setFrame(f, display: true)
    }
}

private final class DockIconView: NSView {
    weak var panel: DockIconPanel?
    private var downScreen: CGPoint?
    private var moved = false

    init(panel: DockIconPanel) {
        self.panel = panel
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 2, dy: 2)
        NSColor(white: 0.1, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.width * 0.28, yRadius: r.width * 0.28).fill()
        NSColor(white: 1, alpha: 0.2).setStroke()
        let border = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: r.width * 0.28, yRadius: r.width * 0.28)
        border.lineWidth = 1
        border.stroke()
        if let img = NSImage(systemSymbolName: "keyboard", accessibilityDescription: tr("展开键盘", "Show keyboard")) {
            let cfg = NSImage.SymbolConfiguration(pointSize: r.width * 0.38, weight: .medium)
                .applying(.init(paletteColors: [.white]))
            let sym = img.withSymbolConfiguration(cfg) ?? img
            let s = sym.size
            sym.draw(in: CGRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }

    private func screenPoint(_ e: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: e.locationInWindow) ?? NSEvent.mouseLocation
    }

    override func mouseDown(with e: NSEvent) {
        downScreen = screenPoint(e)
        moved = false
    }

    override func mouseDragged(with e: NSEvent) {
        guard let d = downScreen else { return }
        let p = screenPoint(e)
        if abs(p.y - d.y) > 4 || abs(p.x - d.x) > 4 { moved = true }
        if moved { panel?.slide(toY: p.y) }
    }

    override func mouseUp(with e: NSEvent) {
        defer { downScreen = nil }
        if !moved { panel?.onTap?() }
    }
}
