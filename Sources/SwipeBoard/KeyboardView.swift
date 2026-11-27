import AppKit
import SwipeCore

/// 画键盘、处理点击和滑动。坐标换算：键盘单位（键宽 = 1）↔ 视图点。
final class KeyboardView: NSView {
    let controller: InputController

    /// 本次滑动的轨迹（视图坐标），松手后保留到下次按下，便于看清刚才画了什么。
    private var trail: [CGPoint] = []
    private var trailFaded = false
    private var pressedKey: Key?
    private var isSwiping = false
    private var downUnit: CGPoint?
    private var swipeUnits: [CGPoint] = []

    /// 滑过多远（键宽）算滑动而不是点击。
    private let swipeThreshold: CGFloat = 0.6

    init(controller: InputController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: - 尺寸

    static let paddingUnits: CGFloat = 0.15
    static let candidateUnits: CGFloat = 0.9

    /// 给定宽度时视图应有的高度。
    static func height(forWidth w: CGFloat) -> CGFloat {
        let u = w / (KeyboardLayout.width + 2 * paddingUnits)
        return u * (KeyboardLayout.rows + candidateUnits + 2 * paddingUnits)
    }

    private var unit: CGFloat { bounds.width / (KeyboardLayout.width + 2 * Self.paddingUnits) }
    private var pad: CGFloat { unit * Self.paddingUnits }
    private var keysOrigin: CGPoint { CGPoint(x: pad, y: pad + unit * Self.candidateUnits) }

    private func toUnit(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - keysOrigin.x) / unit, y: (p.y - keysOrigin.y) / unit)
    }

    private func toView(_ r: CGRect) -> CGRect {
        CGRect(x: keysOrigin.x + r.minX * unit, y: keysOrigin.y + r.minY * unit,
               width: r.width * unit, height: r.height * unit)
    }

    private func candidateRect(_ i: Int) -> CGRect {
        CGRect(x: pad + CGFloat(i) * 3 * unit, y: pad, width: 3 * unit, height: Self.candidateUnits * unit)
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        let u = unit
        NSColor(white: 0.08, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: u * 0.3, yRadius: u * 0.3).fill()

        drawCandidates(u)

        let layer = controller.layer
        for key in KeyboardLayout.keys(for: layer) {
            let r = toView(key.frame).insetBy(dx: u * 0.06, dy: u * 0.06)
            let isPressed = key == pressedKey && !isSwiping
            let isSpecial = !(key.isLetter || key.action == .space)
            let fill: NSColor
            if isPressed {
                fill = .controlAccentColor
            } else if key.action == .shift && controller.shift != .off {
                fill = NSColor(white: 0.85, alpha: 1)
            } else {
                fill = NSColor(white: isSpecial ? 0.2 : 0.3, alpha: 1)
            }
            fill.setFill()
            NSBezierPath(roundedRect: r, xRadius: u * 0.12, yRadius: u * 0.12).fill()
            drawLabel(for: key, in: r, u: u)
        }

        if trail.count > 1 {
            let path = NSBezierPath()
            path.move(to: trail[0])
            for p in trail.dropFirst() { path.line(to: p) }
            path.lineWidth = u * 0.14
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.systemTeal.withAlphaComponent(trailFaded ? 0.3 : 0.85).setStroke()
            path.stroke()
        }
    }

    private func drawCandidates(_ u: CGFloat) {
        let cands = controller.candidates
        for i in 0..<3 {
            let r = candidateRect(i)
            if i > 0 {
                NSColor(white: 1, alpha: 0.15).setFill()
                NSRect(x: r.minX, y: r.minY + r.height * 0.2, width: max(1, u * 0.02), height: r.height * 0.6).fill()
            }
            guard i < cands.count else { continue }
            let selected = i == controller.selectedCandidate
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: u * 0.42, weight: selected ? .bold : .regular),
                .foregroundColor: selected ? NSColor.systemTeal : NSColor(white: 0.9, alpha: 1),
            ]
            drawCentered(cands[i], attrs: attrs, in: r)
        }
    }

    private func drawLabel(for key: Key, in r: CGRect, u: CGFloat) {
        let color = key.action == .shift && controller.shift != .off ? NSColor.black : NSColor.white
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.3, weight: .medium), .foregroundColor: color]
        let big: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.48, weight: .regular), .foregroundColor: color]
        switch key.action {
        case .char(let c):
            let text = controller.shift != .off ? String(c).uppercased() : String(c)
            drawCentered(text, attrs: big, in: r)
        case .shift:
            drawCentered(controller.shift == .locked ? "⇪" : "⇧", attrs: big, in: r)
        case .space:
            drawCentered("space", attrs: small, in: r)
        case .globe:
            // 预留的语言键：地球图标 + 当前语言。
            let icon = r.divided(atDistance: r.height * 0.58, from: .minYEdge)
            if let img = NSImage(systemSymbolName: "globe", accessibilityDescription: "语言") {
                let cfg = NSImage.SymbolConfiguration(pointSize: u * 0.32, weight: .regular)
                    .applying(.init(paletteColors: [color]))
                let sym = img.withSymbolConfiguration(cfg) ?? img
                let s = sym.size
                sym.draw(in: CGRect(x: icon.slice.midX - s.width / 2, y: icon.slice.maxY - s.height - u * 0.02,
                                    width: s.width, height: s.height))
            }
            let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.22, weight: .semibold), .foregroundColor: color.withAlphaComponent(0.8)]
            drawCentered(controller.currentLanguage, attrs: label,
                         in: CGRect(x: r.minX, y: icon.remainder.minY, width: r.width, height: icon.remainder.height * 0.8))
        default:
            drawCentered(key.label, attrs: key.label.count > 1 ? small : big, in: r)
        }
    }

    private func drawCentered(_ s: String, attrs: [NSAttributedString.Key: Any], in r: CGRect) {
        let str = NSAttributedString(string: s, attributes: attrs)
        let size = str.size()
        str.draw(at: CGPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        begin(at: p)
    }

    override func mouseDragged(with event: NSEvent) {
        move(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        end(at: convert(event.locationInWindow, from: nil))
    }

    func begin(at p: CGPoint) {
        trail = [p]
        trailFaded = false
        isSwiping = false
        let up = toUnit(p)
        downUnit = up
        swipeUnits = [up]
        pressedKey = up.y >= 0 ? KeyboardLayout.key(at: up, layer: controller.layer) : nil
        needsDisplay = true
    }

    func move(to p: CGPoint) {
        guard let start = downUnit else { return }
        let up = toUnit(p)
        swipeUnits.append(up)
        trail.append(p)
        if !isSwiping, controller.layer == .letters, pressedKey?.isLetter == true,
           up.distance(to: start) > swipeThreshold {
            isSwiping = true
        }
        if !isSwiping {
            pressedKey = up.y >= 0 ? KeyboardLayout.key(at: up, layer: controller.layer) : nil
        }
        needsDisplay = true
    }

    func end(at p: CGPoint) {
        defer {
            downUnit = nil
            pressedKey = nil
            isSwiping = false
            trailFaded = true
            needsDisplay = true
        }
        guard downUnit != nil else { return }
        if isSwiping {
            controller.swipe(swipeUnits)
            return
        }
        trail = []
        // 点击：候选栏或键。
        if p.y < keysOrigin.y {
            for i in 0..<3 where candidateRect(i).contains(p) { controller.pickCandidate(i) }
            return
        }
        if let key = pressedKey { controller.tap(key) }
    }

    /// 截图用：用一串键盘坐标模拟一次滑动。
    func simulateSwipe(units: [CGPoint]) {
        let pts = units.map { CGPoint(x: keysOrigin.x + $0.x * unit, y: keysOrigin.y + $0.y * unit) }
        guard let first = pts.first else { return }
        begin(at: first)
        for p in pts.dropFirst() { move(to: p) }
        end(at: pts.last!)
    }
}
