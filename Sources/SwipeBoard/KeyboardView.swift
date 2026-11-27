import AppKit
import SwipeCore

/// 画键盘、处理点击和滑动。坐标换算：键盘单位（键宽 = 1）↔ 视图点。
final class KeyboardView: NSView {
    let controller: InputController

    /// 本次滑动的轨迹（视图坐标），松手后保留到下次按下，便于看清刚才画了什么。
    /// 轨迹画在单独的一层上，变了只重画变化的那一小块（见 trailChanged）。
    private var trail: [CGPoint] = [] { didSet { trailChanged(from: oldValue) } }
    private var trailFaded = false { didSet { if trailFaded != oldValue { trailView.setNeedsDisplay(Self.bounds(of: trail, pad: trailPad)) } } }
    private var pressedKey: Key?
    private var isSwiping = false
    private var downUnit: CGPoint?
    private var swipeUnits: [CGPoint] = []
    private var swipeTimes: [Double] = []
    private var downTime = Date()

    /// 滑过多远（键宽）算滑动而不是点击。
    private let swipeThreshold: CGFloat = 0.6
    /// 空格键上横向每滑这么多（键宽）光标移动一格。
    private let cursorStep: CGFloat = 0.35
    /// 正在空格键上滑动移动光标；cursorAnchorX 是上次移动光标时的横坐标（键盘坐标）。
    private var cursorMode = false
    private var cursorAnchorX: CGFloat = 0
    /// 按住退格往左滑：每 deleteStep 个键宽多删一个词；deleteCount 是松手时要删的词数。
    private let deleteStep: CGFloat = 0.6
    private var deleteMode = false
    private var deleteCount = 0

    init(controller: InputController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Self.backgroundColor.cgColor
        addSubview(keysView)
        addSubview(trailView)
    }

    // MARK: - 分层重画
    //
    // 整块重画在 4K 像素数下约 5 ms，滑动时每动一下都整块重画太浪费（120 帧每帧只有 8.3 ms）。
    // 所以分成三层，各自只在自己的内容变了时重画：
    // - 本视图：顶部拖动条、候选栏。背景是图层的 backgroundColor，由显卡合成，不重画。
    // - keysView：所有按键。按下、松开只重画变了的那一两个键；切换大小写、符号层、语言时整层重画。
    // - trailView：滑动轨迹。每动一下只重画新增的那一小段。

    private lazy var keysView = PaintView { [unowned self] r in self.drawKeys(in: r) }
    private lazy var trailView = PaintView { [unowned self] r in self.drawTrail(in: r) }
    /// 按键层和轨迹层（测速用）。
    var paintLayers: [NSView] { [keysView, trailView] }

    /// 按键层整体的样子：变了就整层重画。
    private struct KeysLook: Equatable {
        var layer: Layer
        var shift: ShiftState
        var language: String
    }
    private var drawnLook: KeysLook?
    /// 上次通知重画时，几个会单独变化的键的样子。
    private var drawnPressed: Key?
    private var drawnDelete: Int?
    private var drawnCursor = false

    /// 显示成“按下”的键（滑动中、滑动删词时不显示）。
    private var highlightedKey: Key? {
        guard let k = pressedKey, !isSwiping, !(deleteMode && k.action == .backspace) else { return nil }
        return k
    }

    /// 比较按键层上次画的样子和现在的状态，只通知重画变了的部分。
    private func syncKeys() {
        let look = KeysLook(layer: controller.layer, shift: controller.shift, language: controller.currentLanguage)
        let pressed = highlightedKey
        let delete = deleteMode ? deleteCount : nil
        defer { drawnLook = look; drawnPressed = pressed; drawnDelete = delete; drawnCursor = cursorMode }
        guard look == drawnLook else { keysView.needsDisplay = true; return }
        func dirty(_ k: Key?) { if let k { keysView.setNeedsDisplay(toView(k.frame).insetBy(dx: -2, dy: -2)) } }
        if pressed != drawnPressed { dirty(drawnPressed); dirty(pressed) }
        if delete != drawnDelete { dirty(KeyboardLayout.keys(for: look.layer).first { $0.action == .backspace }) }
        if cursorMode != drawnCursor { dirty(KeyboardLayout.keys(for: look.layer).first { $0.action == .space }) }
    }

    /// 本视图自己只画按键区上方的部分（按键区的背景不会变），按键层另外同步。
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            guard newValue else { super.needsDisplay = false; return }
            syncKeys()
            let r = CGRect(x: 0, y: 0, width: bounds.width, height: keysOrigin.y - unit * KeyboardLayout.numberRowHeight)
            super.setNeedsDisplay(r)
            PaintView.record(self, r)
        }
    }

    // 整块的圆角背景由图层合成（显卡做），不在 draw 里填：整块填一遍半透明圆角矩形，
    // 2380 px 宽时约 10 ms，占整块重画的大头（2026-11-28 测）。截图（cacheDisplay）不带图层属性，截图时才自己填。
    static let backgroundColor = NSColor(white: 0.08, alpha: 0.94)
    private var drawsBackground = false

    /// 整块键盘的截图（带背景）：缩放时的快照、--snapshot 用。
    func snapshot() -> NSBitmapImageRep? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        drawsBackground = true
        defer { drawsBackground = false }
        cacheDisplay(in: bounds, to: rep)
        return rep
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        layer?.cornerRadius = unit * 0.3
        keysView.frame = bounds
        trailView.frame = bounds
        redrawAll()
    }

    /// 整块重画：三层全部。
    private func redrawAll() {
        drawnLook = nil
        super.setNeedsDisplay(bounds)
        keysView.needsDisplay = true
        trailView.needsDisplay = true
    }

    private var trailWidth: CGFloat { unit * 0.14 }
    private var trailPad: CGFloat { trailWidth + 2 }

    private static func bounds(of pts: [CGPoint], pad: CGFloat) -> CGRect {
        guard let f = pts.first else { return .null }
        var r = CGRect(origin: f, size: .zero)
        for p in pts.dropFirst() { r = r.union(CGRect(origin: p, size: .zero)) }
        return r.insetBy(dx: -pad, dy: -pad)
    }

    /// 轨迹变了：只是末尾多了一个点，就只重画新的那一段；否则重画新旧轨迹覆盖的范围。
    private func trailChanged(from old: [CGPoint]) {
        if trail.count == old.count + 1, old.count >= 1, trail[old.count - 1] == old[old.count - 1] {
            trailView.setNeedsDisplay(Self.bounds(of: Array(trail.suffix(2)), pad: trailPad))
        } else {
            let r = Self.bounds(of: old, pad: trailPad).union(Self.bounds(of: trail, pad: trailPad))
            if !r.isNull { trailView.setNeedsDisplay(r) }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: - 尺寸

    static let paddingUnits: CGFloat = 0.15
    /// 顶部拖动条：中间拖动移动键盘，右上角拖动缩放。
    static let handleUnits: CGFloat = 0.35
    /// 候选栏：上面一行大字（主候选），下面一行小字（次候选，中文模式下是我们识别出的拼音）。
    static let mainCandidateUnits: CGFloat = 0.75
    static let subCandidateUnits: CGFloat = 0.4
    static var candidateUnits: CGFloat { mainCandidateUnits + subCandidateUnits }

    /// 给定宽度时视图应有的高度。
    static func height(forWidth w: CGFloat) -> CGFloat {
        let u = w / (KeyboardLayout.width + 2 * paddingUnits)
        return u * (KeyboardLayout.rows + KeyboardLayout.numberRowHeight + candidateUnits + handleUnits + 2 * paddingUnits)
    }

    private var unit: CGFloat { bounds.width / (KeyboardLayout.width + 2 * Self.paddingUnits) }
    private var pad: CGFloat { unit * Self.paddingUnits }
    private var candidateTop: CGFloat { pad + unit * Self.handleUnits }
    /// 键盘坐标原点（字母区左上角）在视图里的位置；数字行在它上方。
    private var keysOrigin: CGPoint {
        CGPoint(x: pad, y: candidateTop + unit * (Self.candidateUnits + KeyboardLayout.numberRowHeight))
    }

    /// 顶部拖动条（视图坐标）。
    private var handleStrip: CGRect { CGRect(x: 0, y: 0, width: bounds.width, height: candidateTop) }
    /// 右上角缩放手柄。
    private var resizeGrip: CGRect {
        CGRect(x: bounds.width - unit * 0.9, y: 0, width: unit * 0.9, height: candidateTop + unit * 0.1)
    }

    private enum WindowDrag { case move, resize }
    private var windowDrag: WindowDrag?

    private func toUnit(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - keysOrigin.x) / unit, y: (p.y - keysOrigin.y) / unit)
    }

    private func toView(_ r: CGRect) -> CGRect {
        CGRect(x: keysOrigin.x + r.minX * unit, y: keysOrigin.y + r.minY * unit,
               width: r.width * unit, height: r.height * unit)
    }

    /// 主候选行（大字）和次候选行（小字）。
    private var mainRow: CGRect {
        CGRect(x: pad, y: candidateTop, width: bounds.width - 2 * pad, height: Self.mainCandidateUnits * unit)
    }
    private var subRow: CGRect {
        CGRect(x: pad, y: mainRow.maxY, width: bounds.width - 2 * pad, height: Self.subCandidateUnits * unit)
    }
    private func slot(_ i: Int, in row: CGRect) -> CGRect {
        CGRect(x: row.minX + CGFloat(i) * row.width / 3, y: row.minY, width: row.width / 3, height: row.height)
    }

    /// 系统输入法的候选（中文模式，由 App 读入）。非空时主候选行显示它们，我们的拼音候选挪到次候选行。
    var systemCandidates: [String] = [] { didSet { needsDisplay = true } }
    /// 点了第 i 个系统候选。
    var onPickSystem: ((Int) -> Void)?
    /// 每次点击、滑动、点候选之后调用（App 用它刷新系统候选）。
    var afterInput: (() -> Void)?
    /// 滑动删词时选区变了（App 用它去读选中的文字）。
    var onDeleteSelectionChange: (() -> Void)?
    /// 滑动删词松手时问 App：焦点还在开始滑动时的那个 App 吗？不在就不删。
    var isDeleteTargetUnchanged: (() -> Bool)?
    /// 滑动删词时要删掉的文字（从目标文本框读到的选区），显示在候选栏。
    var deletePreview: String? { didSet { needsDisplay = true } }
    /// 最近一次绘制时各系统候选的位置，用于点击判断。
    private var systemRects: [CGRect] = []

    private var showsSystem: Bool { controller.language.kind == .pinyin && !systemCandidates.isEmpty }

    // MARK: - 绘制

    /// 调试（--probe-drag）：各层 draw 被调用的次数。
    static var drawCount = 0

    override func draw(_ dirtyRect: NSRect) {
        Self.drawCount += 1
        let u = unit
        if drawsBackground {
            Self.backgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: u * 0.3, yRadius: u * 0.3).fill()
        }
        drawHandles(u)
        drawCandidates(u)
    }

    /// 按键层：只画和 dirtyRect 相交的键。
    private func drawKeys(in dirtyRect: NSRect) {
        let u = unit
        let layer = controller.layer
        let highlighted = highlightedKey
        for key in KeyboardLayout.keys(for: layer) {
            let r = toView(key.frame).insetBy(dx: u * 0.06, dy: u * 0.06)
            guard r.intersects(dirtyRect) else { continue }
            let isPressed = key == highlighted
            let isSpecial = !(key.isLetter || key.action == .space)
            let fill: NSColor
            if isPressed {
                fill = .controlAccentColor
            } else if key.action == .shift && controller.shift != .off {
                fill = NSColor(white: 0.85, alpha: 1)
            } else {
                fill = NSColor(white: isSpecial ? 0.2 : 0.3, alpha: 1)
            }
            (deleteMode && key.action == .backspace && deleteCount > 0 ? NSColor.systemRed : fill).setFill()
            NSBezierPath(roundedRect: r, xRadius: u * 0.12, yRadius: u * 0.12).fill()
            drawLabel(for: key, in: r, u: u)
        }
    }

    /// 轨迹层。
    private func drawTrail(in dirtyRect: NSRect) {
        if trail.count > 1 {
            let path = NSBezierPath()
            path.move(to: trail[0])
            for p in trail.dropFirst() { path.line(to: p) }
            path.lineWidth = trailWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.systemTeal.withAlphaComponent(trailFaded ? 0.3 : 0.85).setStroke()
            path.stroke()
        }
    }

    private func drawHandles(_ u: CGFloat) {
        let active = windowDrag == .move
        NSColor(white: 1, alpha: active ? 0.6 : 0.28).setFill()
        let pill = CGRect(x: bounds.midX - u * 0.6, y: pad + u * 0.08, width: u * 1.2, height: u * 0.09)
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        let grip = resizeGrip
        if let img = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "缩放") {
            let alpha: CGFloat = windowDrag == .resize ? 0.9 : 0.55
            let cfg = NSImage.SymbolConfiguration(pointSize: u * 0.22, weight: .semibold)
                .applying(.init(paletteColors: [NSColor(white: 1, alpha: alpha)]))
            let sym = img.withSymbolConfiguration(cfg) ?? img
            let sz = sym.size
            sym.draw(in: CGRect(x: grip.maxX - pad - sz.width - u * 0.05, y: pad + u * 0.02, width: sz.width, height: sz.height))
        }
    }

    private func drawCandidates(_ u: CGFloat) {
        systemRects = []
        if deleteMode {
            // 滑动删词中：显示将要删掉的文字（读不到时只显示词数）。
            let text: String
            if deleteCount == 0 {
                text = "松手取消"
            } else if let p = deletePreview, !p.isEmpty {
                let shown = p.count > 40 ? "…" + String(p.suffix(40)) : p
                text = "将删除：" + shown.trimmingCharacters(in: .newlines)
            } else {
                text = "将删除 \(deleteCount) 个词"
            }
            drawCentered(text, attrs: [.font: NSFont.systemFont(ofSize: u * 0.36, weight: .medium),
                                       .foregroundColor: deleteCount == 0 ? NSColor(white: 0.7, alpha: 1) : NSColor.systemRed],
                         in: mainRow)
            return
        }
        if controller.canUndoDelete, controller.candidates.isEmpty, !showsSystem {
            drawCentered("↩︎  撤销删除", attrs: [.font: NSFont.systemFont(ofSize: u * 0.36, weight: .medium),
                                              .foregroundColor: NSColor.systemOrange], in: mainRow)
            return
        }
        if showsSystem {
            drawSystemCandidates(u)
            drawOwnCandidates(u, in: subRow, small: true)
        } else {
            drawOwnCandidates(u, in: mainRow, small: false)
        }
    }

    /// 系统候选：从左到右排，带编号（和数字键对应），放不下的不画。
    private func drawSystemCandidates(_ u: CGFloat) {
        let row = mainRow
        var x = row.minX + u * 0.1
        let font = NSFont.systemFont(ofSize: u * 0.42)
        let numFont = NSFont.systemFont(ofSize: u * 0.22, weight: .semibold)
        for (i, text) in systemCandidates.enumerated() {
            let num = NSAttributedString(string: i < 9 ? "\(i + 1)" : (i == 9 ? "0" : ""), attributes: [
                .font: numFont, .foregroundColor: NSColor(white: 1, alpha: 0.45)])
            let word = NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: i == 0 ? NSColor.systemTeal : NSColor(white: 0.92, alpha: 1)])
            let w = num.size().width + u * 0.08 + word.size().width + u * 0.35
            guard x + w <= row.maxX, i < 10 else { break }
            let r = CGRect(x: x, y: row.minY, width: w, height: row.height)
            num.draw(at: CGPoint(x: x, y: row.midY - word.size().height / 2 + u * 0.04))
            word.draw(at: CGPoint(x: x + num.size().width + u * 0.08, y: row.midY - word.size().height / 2))
            systemRects.append(r)
            x += w
        }
    }

    /// 我们自己的候选（英文单词，或拼音）。small 为 true 时画成一行小字。
    private func drawOwnCandidates(_ u: CGFloat, in row: CGRect, small: Bool) {
        let cands = controller.candidates
        for i in 0..<3 {
            let r = slot(i, in: row)
            if i > 0 {
                NSColor(white: 1, alpha: 0.15).setFill()
                NSRect(x: r.minX, y: r.minY + r.height * 0.2, width: max(1, u * 0.02), height: r.height * 0.6).fill()
            }
            guard i < cands.count else { continue }
            let selected = i == controller.selectedCandidate
            let color = selected ? NSColor.systemTeal : NSColor(white: 0.9, alpha: small ? 0.7 : 1)
            if small {
                // 次候选行：拼音 + 对应的常用字，一行小字。
                let text = controller.label(at: i) + (controller.hint(at: i).map { "  " + ($0.split(separator: "/").first.map(String.init) ?? $0) } ?? "")
                drawCentered(text, attrs: [.font: NSFont.systemFont(ofSize: u * 0.24, weight: selected ? .semibold : .regular),
                                           .foregroundColor: color], in: r)
            } else if let hint = controller.hint(at: i) {
                // 拼音候选（读不到系统候选时）：上面是常用汉字，下面是拼音。
                let top = r.divided(atDistance: r.height * 0.62, from: .minYEdge)
                drawCentered(hint.replacingOccurrences(of: "/", with: " · "), attrs: [
                    .font: NSFont.systemFont(ofSize: u * 0.32, weight: selected ? .bold : .regular), .foregroundColor: color],
                    in: top.slice.offsetBy(dx: 0, dy: u * 0.05))
                drawCentered(controller.label(at: i), attrs: [
                    .font: NSFont.systemFont(ofSize: u * 0.2), .foregroundColor: color.withAlphaComponent(0.75)],
                    in: top.remainder.offsetBy(dx: 0, dy: -u * 0.03))
            } else {
                drawCentered(cands[i], attrs: [
                    .font: NSFont.systemFont(ofSize: u * 0.42, weight: selected ? .bold : .regular), .foregroundColor: color], in: r)
            }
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
            drawCentered(cursorMode ? "◀  移动光标  ▶" : "space", attrs: small, in: r)
        case .backspace where deleteMode:
            drawCentered(deleteCount > 0 ? "删 \(deleteCount) 词" : "取消", attrs: small, in: r)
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
        if resizeGrip.contains(p) {
            beginWindowDrag(.resize, at: screenPoint(event))
        } else if handleStrip.contains(p) {
            windowDrag = .move
            needsDisplay = true
            (window as? KeyboardPanel)?.nativeMove(with: event) { [weak self] in
                self?.windowDrag = nil
                self?.needsDisplay = true
            }
        } else {
            begin(at: p)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        // 移动由系统拖动（KeyboardPanel.nativeMove），这里只把光标位置交给它算速度、查边缘，不挪窗口，
        // 否则两边会互相拉扯。
        if windowDrag == .move { (window as? KeyboardPanel)?.nativeTrack(time: event.timestamp); return }
        if windowDrag != nil {
            (window as? KeyboardPanel)?.dragUpdate(to: screenPoint(event), time: event.timestamp)
            return
        }
        move(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        // 系统拖动的收尾由 nativeMove 检测到松手后处理。
        if windowDrag == .move { return }
        if windowDrag != nil {
            (window as? KeyboardPanel)?.dragEnd(at: screenPoint(event), time: event.timestamp)
            windowDrag = nil
            needsDisplay = true
            return
        }
        end(at: convert(event.locationInWindow, from: nil))
    }

    /// 事件在屏幕上的位置。用事件自带的坐标而不是 NSEvent.mouseLocation，合成的鼠标事件也能正确处理。
    private func screenPoint(_ event: NSEvent) -> CGPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    private func beginWindowDrag(_ kind: WindowDrag, at p: CGPoint) {
        windowDrag = kind
        (window as? KeyboardPanel)?.dragBegin(resize: kind == .resize, at: p)
        needsDisplay = true
    }

    func begin(at p: CGPoint) {
        trail = [p]
        trailFaded = false
        isSwiping = false
        let up = toUnit(p)
        downUnit = up
        cursorMode = false
        deleteMode = false
        deleteCount = 0
        cursorAnchorX = up.x
        swipeUnits = [up]
        downTime = Date()
        swipeTimes = [0]
        pressedKey = up.y >= KeyboardLayout.top ? KeyboardLayout.key(at: up, layer: controller.layer) : nil
        needsDisplay = true
    }

    func move(to p: CGPoint) {
        guard let start = downUnit else { return }
        let up = toUnit(p)
        swipeUnits.append(up)
        swipeTimes.append(Date().timeIntervalSince(downTime) * 1000)
        trail.append(p)
        if !isSwiping, controller.layer == .letters, pressedKey?.isLetter == true,
           up.distance(to: start) > swipeThreshold {
            isSwiping = true
        }
        // 按住退格往左滑：选要删几个词，松手再删（仿 Gboard）。
        if pressedKey?.action == .backspace || deleteMode {
            trail = []
            let n = max(0, Int((start.x - up.x) / deleteStep))
            if n > 0 { deleteMode = true }
            if deleteMode, n != deleteCount {
                deleteCount = n
                // 实时预览：在目标文本框里扩大或缩小选区。
                controller.previewDelete(n)
                onDeleteSelectionChange?()
                needsDisplay = true
            }
            syncKeys()
            return
        }
        // 按住空格左右滑：移动光标（仿 Gboard）。
        if pressedKey?.action == .space || cursorMode {
            trail = []
            let steps = Int((up.x - cursorAnchorX) / cursorStep)
            if steps != 0 {
                cursorMode = true
                cursorAnchorX += CGFloat(steps) * cursorStep
                controller.moveCursor(by: steps)
            }
            syncKeys()
            return
        }
        if !isSwiping {
            pressedKey = up.y >= KeyboardLayout.top ? KeyboardLayout.key(at: up, layer: controller.layer) : nil
        }
        // 滑动中候选栏不变，只同步按键层（按下的键可能换了），轨迹层由 trail 自己通知。
        syncKeys()
    }

    func end(at p: CGPoint) {
        defer {
            downUnit = nil
            pressedKey = nil
            isSwiping = false
            cursorMode = false
            deleteMode = false
            deleteCount = 0
            trailFaded = true
            needsDisplay = true
            controller.whenIdle { [weak self] in self?.afterInput?() }
        }
        guard downUnit != nil else { return }
        if isSwiping {
            controller.swipe(swipeUnits, times: swipeTimes)
            return
        }
        trail = []
        if cursorMode { return }
        if deleteMode {
            controller.commitDelete(sameTarget: isDeleteTargetUnchanged?() ?? true)
            deletePreview = nil
            return
        }
        // 点击：候选栏或键。
        if p.y < keysOrigin.y + KeyboardLayout.top * unit {
            if controller.canUndoDelete, controller.candidates.isEmpty, !showsSystem {
                if mainRow.contains(p) { controller.undoDelete() }
                return
            }
            if showsSystem {
                if let i = systemRects.firstIndex(where: { $0.contains(p) }) { onPickSystem?(i); return }
                for i in 0..<3 where slot(i, in: subRow).contains(p) { controller.pickCandidate(i) }
            } else {
                for i in 0..<3 where slot(i, in: mainRow).contains(p) { controller.pickCandidate(i) }
            }
            return
        }
        if let key = pressedKey { controller.tap(key, at: toUnit(p)) }
    }

    /// 调试用：按住退格往左滑 keys 个键宽，停住 hold 秒后松手（用来检查滑动删词的实时预览）。
    func simulateBackspaceSlide(keys: CGFloat, hold: Double) {
        guard let bs = KeyboardLayout.keys(for: controller.layer).first(where: { $0.action == .backspace }) else { return }
        let c = bs.center
        let toView = { (p: CGPoint) in CGPoint(x: self.keysOrigin.x + p.x * self.unit, y: self.keysOrigin.y + p.y * self.unit) }
        begin(at: toView(c))
        var x: CGFloat = 0
        while x < keys { x = min(keys, x + 0.1); move(to: toView(CGPoint(x: c.x - x, y: c.y))) }
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
            self.end(at: toView(CGPoint(x: c.x - keys, y: c.y)))
        }
    }

    // 重画测速用（--bench-draw）：按键盘坐标逐步模拟一次滑动，不触发识别以外的副作用。
    private func unitToView(_ p: CGPoint) -> CGPoint { CGPoint(x: keysOrigin.x + p.x * unit, y: keysOrigin.y + p.y * unit) }
    /// 调试（--probe-drag）：模拟拖动缩放的开始和结束（缩放手柄高亮）。
    func setResizingForProbe(_ on: Bool) { windowDrag = on ? .resize : nil; needsDisplay = true }
    func beginForBench(units: [CGPoint]) { if let f = units.first { begin(at: unitToView(f)) } }
    func moveForBench(unit p: CGPoint) { move(to: unitToView(p)) }
    func endForBench(unit p: CGPoint) { end(at: unitToView(p)) }

    /// 截图用：用一串键盘坐标模拟一次滑动。
    func simulateSwipe(units: [CGPoint]) {
        let pts = units.map { CGPoint(x: keysOrigin.x + $0.x * unit, y: keysOrigin.y + $0.y * unit) }
        guard let first = pts.first else { return }
        begin(at: first)
        for p in pts.dropFirst() { move(to: p) }
        end(at: pts.last!)
    }
}

/// 键盘的一层（按键层、轨迹层）：铺满整个键盘，不接收鼠标，内容由 paint 画。
/// 有自己的图层，所以别的层重画时它不用重画。
final class PaintView: NSView {
    private let paint: (NSRect) -> Void

    init(paint: @escaping (NSRect) -> Void) {
        self.paint = paint
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { KeyboardView.drawCount += 1; paint(dirtyRect) }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set { super.needsDisplay = newValue; if newValue { Self.record(self, bounds) } }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        Self.record(self, invalidRect)
    }

    // 重画测速（--bench-draw）用：记下每个视图被要求重画的范围，测速时按这些范围逐个画。
    static var recording = false
    static var pending: [(view: NSView, rect: CGRect)] = []
    static func record(_ view: NSView, _ rect: CGRect) {
        guard recording, !rect.isNull, !rect.isEmpty else { return }
        pending.append((view, rect))
    }
}
