import AppKit
import SwipeCore

/// 画键盘、处理点击和滑动。坐标换算：键盘单位（键宽 = 1）↔ 视图点。
final class KeyboardView: NSView {
    let controller: InputController

    /// 本次滑动的轨迹（视图坐标），松手后保留到下次按下，便于看清刚才画了什么。
    /// 轨迹由 CAShapeLayer 画（显卡），主线程只更新路径。
    private var trail: [CGPoint] = [] { didSet { trailView.points = trail } }
    private var trailFaded = false { didSet { trailView.faded = trailFaded } }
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
        addSubview(topView)
        addSubview(keysView)
        addSubview(tilesView)
        addSubview(trailView)
    }

    // MARK: - 分层重画
    //
    // 120 帧每帧只有 8.3 ms。2026-11-29 在真实窗口里测（外接屏 2 倍缩放、560 pt 宽）：
    // - AppKit 给图层的画布上画图比普通位图慢很多；真实使用时操作之间 CPU 已降频，整层现画按键要 7–10 ms。
    // - 在一张大位图上局部重画也不划算：图层还拿着上一张图，改一个键也要先把整张位图（几 MB）复制一份，3–7 ms。
    // 所以每层都是“完整生成一张小图交给图层”，并且尽量不在操作那一帧生成：
    // - topView：拖动条和候选栏，只有顶部那一条。
    // - keysView：按键底图，永远是“没按下任何键”的样子，按样子（大小写、符号层、语言）缓存，切换时直接换图。
    // - tilesView：按下的键、删词时的退格键、移动光标时的空格键，各自一张键大小的小图盖在底图上。
    // - trailView：滑动轨迹，CAShapeLayer。
    // 背景是本视图图层的 backgroundColor，由显卡合成。

    private lazy var keysView: PaintView = {
        let v = PaintView { [unowned self] r in self.drawKeys(in: r, look: self.currentLook, live: false) }
        v.cachedImage = { [unowned self] scale in
            let look = self.currentLook
            guard let img = self.keysCache[look], img.width == PaintView.pixels(self.bounds.width, scale) else { return nil }
            return img
        }
        v.didRender = { [unowned self] img in
            self.keysCache[self.currentLook] = img
            self.scheduleKeysPrewarm()
        }
        v.name = "按键底图"
        return v
    }()
    private let tilesView = PassThroughView()
    private let trailView = TrailView()
    /// 顶层：拖动条和候选栏。
    private lazy var topView: PaintView = {
        let v = PaintView { [unowned self] r in
            let t0 = CACurrentMediaTime()
            defer { Self.topDrawSeconds += CACurrentMediaTime() - t0 }
            self.drawHandles(self.unit)
            self.drawCandidates(self.unit)
        }
        v.name = "顶层"
        return v
    }()

    /// 按键层整体的样子：变了就整层重画。
    private struct KeysLook: Hashable {
        var layer: Layer
        var shift: ShiftState
        var language: String
    }
    private var drawnLook: KeysLook?

    /// 符号层上没有字母键，也没有 Shift 键，Shift 不影响它的样子，统一记成“关”（少画几种底图）。
    private var currentLook: KeysLook {
        KeysLook(layer: controller.layer, shift: controller.layer == .symbols ? .off : controller.shift,
                 language: controller.currentLanguage)
    }

    // 按键底图按样子缓存，其他常用样子在空闲时提前画好（见上面“分层重画”）。
    private var keysCache: [KeysLook: CGImage] = [:]
    private var prewarmScheduled = false

    /// 空闲时把当前语言常用的几种样子画好，一次画一种，正在操作时往后推。
    private func scheduleKeysPrewarm() {
        guard !prewarmScheduled else { return }
        prewarmScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.prewarmScheduled = false
            guard self.window?.isVisible == true else { return }
            let scale = self.keysView.scale
            if self.downUnit != nil { self.scheduleKeysPrewarm(); return }
            guard let look = self.commonLooks.first(where: { self.keysCache[$0] == nil }),
                  let img = self.renderKeys(look: look, scale: scale) else { return }
            self.keysCache[look] = img
            self.scheduleKeysPrewarm()
        }
    }

    /// 提前画好的样子：当前语言的小写、Shift、大写锁定、符号层，加上其他语言的小写（切换语言时用）。
    private var commonLooks: [KeysLook] {
        let lang = controller.currentLanguage
        return [KeysLook(layer: .letters, shift: .off, language: lang), KeysLook(layer: .letters, shift: .once, language: lang),
                KeysLook(layer: .letters, shift: .locked, language: lang), KeysLook(layer: .symbols, shift: .off, language: lang)]
            + controller.languages.map(\.label).filter { $0 != lang }.map { KeysLook(layer: .letters, shift: .off, language: $0) }
    }

    /// 离屏画一张某种样子的按键底图（格式、色彩空间和 PaintView 一致）。
    private func renderKeys(look: KeysLook, scale: CGFloat) -> CGImage? {
        guard let ctx = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: bounds, scale: scale) { r in self.drawKeys(in: r, look: look, live: false) }
        return ctx.makeImage()
    }

    /// 测速用：把常用样子全部画进缓存。
    func prewarmKeysForBench(scale: CGFloat) {
        for look in commonLooks { keysCache[look] = renderKeys(look: look, scale: scale) }
    }

    /// 测速用：现在缓存里这种样子的底图和现画的比较（没有缓存时返回 nil）。
    /// 能发现“画按键时读了样子以外的状态”：那样缓存的图会和现画的不一样。
    func staleKeysCachePixels() -> Int? {
        let scale = keysView.scale
        guard let cached = keysCache[currentLook],
              let ctx = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: bounds, scale: scale) { r in self.drawKeys(in: r, look: self.currentLook, live: false) }
        guard let fresh = ctx.makeImage() else { return nil }
        return PaintView.diffPixels(cached, fresh)
    }

    private static var dumped = false

    /// 测速用：窗口里每帧做的事——有待重画的层生成新图。
    func commitForBench() {
        for v in [topView, keysView] + tilesView.subviews.compactMap({ $0 as? PaintView }) where v.isDirty { v.updateLayer() }
    }

    /// 测速用：整块重画（第一次显示、缩放松手，没有缓存时）的耗时，毫秒。
    func fullRenderForBench() -> Double {
        let t = CACurrentMediaTime()
        _ = topView.render(scale: topView.scale)
        _ = renderKeys(look: currentLook, scale: keysView.scale)
        return (CACurrentMediaTime() - t) * 1000
    }

    /// 测速用：把“屏幕上显示的”（各层图层里的图拼起来，加上轨迹路径）和现在的状态整块现画比较，
    /// 返回差别明显的像素数。不是 0 说明有该更新的图没更新（如按下的键松开后还亮着、候选变了没重画）。
    func staleForBench() -> Int {
        let scale = keysView.scale
        guard let shown = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: nil),
              let fresh = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: nil) else { return -1 }
        func blit(_ v: NSView) {
            guard let c = v.layer?.contents else { return }
            let img = c as! CGImage
            let f = v.frame
            shown.draw(img, in: CGRect(x: f.minX * scale, y: (bounds.height - f.maxY) * scale,
                                       width: CGFloat(img.width), height: CGFloat(img.height)))
        }
        blit(keysView)
        for t in tilesView.subviews { blit(t) }
        blit(topView)
        PaintView.draw(in: shown, rect: bounds, scale: scale, clear: false) { r in self.trailView.draw(r) }
        PaintView.draw(in: fresh, rect: bounds, scale: scale) { r in
            self.drawHandles(self.unit)
            self.drawCandidates(self.unit)
            self.drawKeys(in: r, look: self.currentLook, live: true)
            self.trailView.draw(r)
        }
        guard let a = shown.makeImage(), let b = fresh.makeImage() else { return -1 }
        let n = PaintView.diffPixels(a, b)
        // 调试：BENCH_DUMP=文件夹 时把第一次不一致的两张图存下来。
        if n > 0, let dir = ProcessInfo.processInfo.environment["BENCH_DUMP"], !Self.dumped {
            Self.dumped = true
            for (img, name) in [(a, "shown"), (b, "fresh")] {
                let rep = NSBitmapImageRep(cgImage: img)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
            }
        }
        return n
    }

    /// 收起键盘时释放缓存的图（大屏上每张十几 MB）。
    func releaseCaches() {
        keysCache = [:]
        symbolCache = [:]
    }

    /// SF Symbol 图标按名字、大小、颜色缓存：每次现做一个要 1–2 ms。
    private var symbolCache: [String: NSImage] = [:]
    func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
        let key = "\(name)|\(size)|\(weight.rawValue)|\(color)"
        if let img = symbolCache[key] { return img }
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
        let sym = img.withSymbolConfiguration(cfg) ?? img
        symbolCache[key] = sym
        return sym
    }

    /// 显示成“按下”的键（滑动中、滑动删词时不显示）。
    private var highlightedKey: Key? {
        guard let k = pressedKey, !isSwiping, !(deleteMode && k.action == .backspace) else { return nil }
        return k
    }

    /// 键现在和“没按下”时不一样的话，返回它的状态（按下、删词、移动光标），否则 nil。
    private func liveState(of key: Key) -> String? {
        var parts: [String] = []
        if key == highlightedKey { parts.append("按下") }
        if deleteMode, key.action == .backspace { parts.append("删词 \(deleteCount)") }
        if cursorMode, key.action == .space { parts.append("移动光标") }
        return parts.isEmpty ? nil : parts.joined(separator: "、")
    }

    /// 各个变了样子的键的小图层（按键在 tilesView 里）。键 → (状态, 视图)。
    private var tiles: [String: (state: String, view: PaintView)] = [:]

    /// 同步按键：底图的样子变了就换底图；按下等状态变了的键，更新各自的小图层。
    private func syncKeys() {
        let look = currentLook
        if look != drawnLook { keysView.needsDisplay = true; drawnLook = look }
        var want: [String: (Key, String)] = [:]
        let keys = KeyboardLayout.keys(for: look.layer)
        for key in [highlightedKey, deleteMode ? keys.first { $0.action == .backspace } : nil,
                    cursorMode ? keys.first { $0.action == .space } : nil].compactMap({ $0 }) {
            if let st = liveState(of: key) { want["\(key.label)|\(key.frame)"] = (key, "\(st)|\(look)") }
        }
        for (id, t) in tiles where want[id] == nil { t.view.removeFromSuperview(); tiles[id] = nil }
        for (id, (key, state)) in want where tiles[id]?.state != state {
            let rect = tileRect(for: key)
            let v = tiles[id]?.view ?? {
                let v = PaintView { [unowned self] r in
                    // 小图层自己的坐标从 0 开始，挪回键盘坐标再画。
                    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
                    ctx.translateBy(x: -rect.minX, y: -rect.minY)
                    self.drawKey(key, look: self.currentLook, state: self.liveState(of: key), u: self.unit)
                }
                v.name = "按键 \(key.label)"
                self.tilesView.addSubview(v)
                return v
            }()
            v.frame = rect
            v.needsDisplay = true
            tiles[id] = (state, v)
        }
    }

    /// 键的小图层范围：变了样子的键画大 1 pt（盖住底图上同一个键的抗锯齿边，不留一圈底色），再留 2 pt 余量，
    /// 对齐到整像素（小图不被拉伸）。
    private func tileRect(for key: Key) -> CGRect {
        let s = keysView.scale
        let r = keyRect(key).insetBy(dx: -3, dy: -3)
        let px = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s).integral
        return CGRect(x: px.minX / s, y: px.minY / s, width: px.width / s, height: px.height / s)
    }

    private func keyRect(_ key: Key) -> CGRect { toView(key.frame).insetBy(dx: unit * 0.06, dy: unit * 0.06) }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            guard newValue else { super.needsDisplay = false; return }
            syncKeys()
            let top = topSignature
            if top != drawnTop { topView.needsDisplay = true; drawnTop = top }
        }
    }

    /// 顶层（拖动条、候选栏）画出来的内容取决于的所有状态，变了才重画顶层。
    /// 漏了哪一项，测速里的漏画检查（staleForBench）会报出来。
    private var topSignature: String {
        var parts: [String] = ["\(String(describing: windowDrag))", "\(deleteMode) \(deleteCount) \(deletePreview ?? "-")",
                               "\(controller.canUndoDelete) \(showsSystem) \(String(describing: controller.selectedCandidate))"]
        parts += systemCandidates
        for i in controller.candidates.indices { parts.append("\(controller.candidates[i])|\(controller.label(at: i))|\(controller.hint(at: i) ?? "")") }
        return parts.joined(separator: "\u{1}")
    }
    private var drawnTop: String?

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
        if bounds.size != oldSize { releaseCaches() }
        layer?.cornerRadius = unit * 0.3
        // 顶层只有顶部那一条，高度对齐到整像素（图不被拉伸）。
        let s = keysView.scale
        topView.frame = CGRect(x: 0, y: 0, width: bounds.width,
                               height: ((keysOrigin.y - unit * KeyboardLayout.numberRowHeight) * s).rounded(.up) / s)
        keysView.frame = bounds
        tilesView.frame = bounds
        trailView.frame = bounds
        trailView.lineWidth = trailWidth
        for (_, t) in tiles { t.view.removeFromSuperview() }
        tiles = [:]
        redrawAll()
    }

    /// 整块重画：三层全部。
    private func redrawAll() {
        drawnLook = nil
        drawnTop = nil
        topView.needsDisplay = true
        syncKeys()
    }

    private var trailWidth: CGFloat { unit * 0.14 }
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

    /// 键盘坐标 → 发 CGEvent 用的全局坐标（原点在主屏左上角）。探针用。
    func eventPoint(forUnit u: CGPoint) -> CGPoint? {
        guard let w = window else { return nil }
        let s = w.convertPoint(toScreen: convert(CGPoint(x: keysOrigin.x + u.x * unit, y: keysOrigin.y + u.y * unit), to: nil))
        return CGPoint(x: s.x, y: NSScreen.screens[0].frame.height - s.y)
    }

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
    /// 累计画图耗时（秒），帧率探针用来区分卡顿是不是画图造成的。
    static var drawSeconds: CFTimeInterval = 0
    /// 其中顶层（拖动条、候选栏）的部分。
    static var topDrawSeconds: CFTimeInterval = 0
    /// 累计处理鼠标事件的耗时（秒，不含画图），帧率探针用。
    static var handlerSeconds: CFTimeInterval = 0

    /// 本视图自己什么都不画（背景是图层属性，内容在三层子视图里），只在截图时填背景。
    override func draw(_ dirtyRect: NSRect) {
        guard drawsBackground else { return }
        Self.backgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: unit * 0.3, yRadius: unit * 0.3).fill()
    }

    /// 画和 dirtyRect 相交的键。live 为 false 时画“没按下”的样子（底图），为 true 时按现在的状态画（测速比较用）。
    private func drawKeys(in dirtyRect: NSRect, look: KeysLook, live: Bool) {
        for key in KeyboardLayout.keys(for: look.layer) where keyRect(key).insetBy(dx: -1, dy: -1).intersects(dirtyRect) {
            drawKey(key, look: look, state: live ? liveState(of: key) : nil, u: unit)
        }
    }

    /// 画一个键。state 不为 nil（按下、删词、移动光标）时画大 1 pt，见 tileRect。
    private func drawKey(_ key: Key, look: KeysLook, state: String?, u: CGFloat) {
        let live = state != nil
        let r = keyRect(key).insetBy(dx: live ? -1 : 0, dy: live ? -1 : 0)
        let isSpecial = !(key.isLetter || key.action == .space)
        let fill: NSColor
        if live && key == highlightedKey {
            fill = .controlAccentColor
        } else if live && deleteMode && key.action == .backspace && deleteCount > 0 {
            fill = .systemRed
        } else if key.action == .shift && look.shift != .off {
            fill = NSColor(white: 0.85, alpha: 1)
        } else {
            fill = NSColor(white: isSpecial ? 0.2 : 0.3, alpha: 1)
        }
        fill.setFill()
        NSBezierPath(roundedRect: r, xRadius: u * 0.12, yRadius: u * 0.12).fill()
        drawLabel(for: key, in: r, u: u, look: look, live: live)
    }

    private func drawHandles(_ u: CGFloat) {
        let active = windowDrag == .move
        NSColor(white: 1, alpha: active ? 0.6 : 0.28).setFill()
        let pill = CGRect(x: bounds.midX - u * 0.6, y: pad + u * 0.08, width: u * 1.2, height: u * 0.09)
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        let grip = resizeGrip
        let alpha: CGFloat = windowDrag == .resize ? 0.9 : 0.55
        if let sym = symbol("arrow.up.left.and.arrow.down.right", size: u * 0.22, weight: .semibold, color: NSColor(white: 1, alpha: alpha)) {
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

    private func drawLabel(for key: Key, in r: CGRect, u: CGFloat, look: KeysLook, live: Bool) {
        let color = key.action == .shift && look.shift != .off ? NSColor.black : NSColor.white
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.3, weight: .medium), .foregroundColor: color]
        let big: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.48, weight: .regular), .foregroundColor: color]
        switch key.action {
        case .char(let c):
            let text = look.shift != .off ? String(c).uppercased() : String(c)
            drawCentered(text, attrs: big, in: r)
        case .shift:
            drawCentered(look.shift == .locked ? "⇪" : "⇧", attrs: big, in: r)
        case .space:
            drawCentered(live && cursorMode ? "◀  移动光标  ▶" : "space", attrs: small, in: r)
        case .backspace where live && deleteMode:
            drawCentered(deleteCount > 0 ? "删 \(deleteCount) 词" : "取消", attrs: small, in: r)
        case .globe:
            // 预留的语言键：地球图标 + 当前语言。
            let icon = r.divided(atDistance: r.height * 0.58, from: .minYEdge)
            if let sym = symbol("globe", size: u * 0.32, weight: .regular, color: color) {
                let s = sym.size
                sym.draw(in: CGRect(x: icon.slice.midX - s.width / 2, y: icon.slice.maxY - s.height - u * 0.02,
                                    width: s.width, height: s.height))
            }
            let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: u * 0.22, weight: .semibold), .foregroundColor: color.withAlphaComponent(0.8)]
            drawCentered(look.language, attrs: label,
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
        let tH = CACurrentMediaTime()
        defer { Self.handlerSeconds += CACurrentMediaTime() - tH }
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
        let tH = CACurrentMediaTime()
        defer { Self.handlerSeconds += CACurrentMediaTime() - tH }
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
        let tH = CACurrentMediaTime()
        defer { Self.handlerSeconds += CACurrentMediaTime() - tH }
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
    /// 测速用：点主候选行的第 i 个候选。
    func tapCandidateForBench(_ i: Int) {
        let p = CGPoint(x: slot(i, in: mainRow).midX, y: mainRow.midY)
        begin(at: p)
        end(at: p)
    }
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

/// 不接收鼠标的容器（按键小图层放在里面）。
final class PassThroughView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 键盘的一层：不接收鼠标，内容由 paint 画。每次要重画时完整生成一张图交给图层（见 KeyboardView “分层重画”）。
final class PaintView: NSView {
    private let paint: (NSRect) -> Void
    /// 有现成的图就直接用（按键底图按样子缓存）。参数是缩放倍数。
    var cachedImage: ((CGFloat) -> CGImage?)?
    /// 现画了一张图之后调用（存进缓存）。
    var didRender: ((CGImage) -> Void)?
    var name = ""
    /// 没有窗口时（测速）用的缩放倍数。
    static var fallbackScale: CGFloat = 2
    /// 调试：环境变量 SWIPEBOARD_SLOWDRAW 设了时，超过 3 ms 的重画写到标准错误。
    static let logSlow = ProcessInfo.processInfo.environment["SWIPEBOARD_SLOWDRAW"] != nil

    init(paint: @escaping (NSRect) -> Void) {
        self.paint = paint
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    var scale: CGFloat { window?.backingScaleFactor ?? Self.fallbackScale }
    static func pixels(_ points: CGFloat, _ scale: CGFloat) -> Int { Int((points * scale).rounded(.up)) }

    /// 截图（cacheDisplay）走这里。
    override func draw(_ dirtyRect: NSRect) { paint(dirtyRect) }

    /// 有待重画（自己记一份：不在窗口里时 AppKit 不保留 needsDisplay，测速要用）。
    private(set) var isDirty = false
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set { super.needsDisplay = newValue; if newValue { isDirty = true } }
    }
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        isDirty = true
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        isDirty = false
        let s = scale
        let t = CACurrentMediaTime()
        var cached = false
        let img: CGImage?
        if let c = cachedImage?(s) {
            img = c; cached = true
        } else {
            img = render(scale: s)
            if let img { didRender?(img) }
        }
        layer.contents = img
        layer.contentsScale = s
        KeyboardView.drawCount += 1
        KeyboardView.drawSeconds += CACurrentMediaTime() - t
        if Self.logSlow, CACurrentMediaTime() - t > 0.003 {
            FileHandle.standardError.write(String(format: "%@ %@ %.2f ms%@\n", name, NSStringFromSize(bounds.size), (CACurrentMediaTime() - t) * 1000,
                                                  cached ? "（用缓存）" : "").data(using: .utf8)!)
        }
    }

    /// 按现在的内容生成一张图。
    func render(scale: CGFloat) -> CGImage? {
        guard let ctx = Self.makeBitmap(size: bounds.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        Self.draw(in: ctx, rect: bounds, scale: scale, paint: paint)
        return ctx.makeImage()
    }

    static func makeBitmap(size: CGSize, scale: CGFloat, colorSpace: CGColorSpace?) -> CGContext? {
        let w = pixels(size.width, scale), h = pixels(size.height, scale)
        guard w > 0, h > 0 else { return nil }
        // 色彩空间要和窗口一致：不一致时系统每次提交画面都要转换一遍，2026-11-29 实测掉帧从 0.7% 升到 3.7%。
        return CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                         space: colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// 在位图上（先清空 rect，clear 为 false 时不清）用 paint 画。坐标是上下翻转的视图坐标。
    static func draw(in ctx: CGContext, rect r: CGRect, scale: CGFloat, clear: Bool = true, paint: (CGRect) -> Void) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: scale, y: -scale)
        if clear { ctx.clear(r) }
        ctx.clip(to: r)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        paint(r)
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }

    /// 两张同尺寸的图逐像素比较，返回差别明显（任一通道差超过 8）的像素数。尺寸不同时返回总像素数。
    static func diffPixels(_ a: CGImage, _ b: CGImage) -> Int {
        guard a.width == b.width, a.height == b.height,
              let da = a.dataProvider?.data, let db = b.dataProvider?.data,
              let pa = CFDataGetBytePtr(da), let pb = CFDataGetBytePtr(db), a.bytesPerRow == b.bytesPerRow else { return a.width * a.height }
        var n = 0
        for y in 0..<a.height {
            let row = y * a.bytesPerRow
            for x in 0..<a.width {
                let k = row + x * 4
                if abs(Int(pa[k]) - Int(pb[k])) > 8 || abs(Int(pa[k + 1]) - Int(pb[k + 1])) > 8
                    || abs(Int(pa[k + 2]) - Int(pb[k + 2])) > 8 || abs(Int(pa[k + 3]) - Int(pb[k + 3])) > 8 { n += 1 }
            }
        }
        return n
    }
}

/// 滑动轨迹：CAShapeLayer 画，主线程只更新路径（显卡画线，不用每步在位图上画）。
final class TrailView: NSView {
    var points: [CGPoint] = [] { didSet { updatePath() } }
    var faded = false { didSet { if faded != oldValue { updateColor() } } }
    var lineWidth: CGFloat = 4 { didSet { shape.lineWidth = lineWidth } }
    private var shape: CAShapeLayer { layer as! CAShapeLayer }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        shape.fillColor = nil
        shape.lineCap = .round
        shape.lineJoin = .round
        updateColor()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { CAShapeLayer() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    private var color: NSColor { NSColor.systemTeal.withAlphaComponent(faded ? 0.3 : 0.85) }
    private func updateColor() { shape.strokeColor = color.cgColor }

    private func updatePath() {
        guard points.count > 1 else { shape.path = nil; return }
        let path = CGMutablePath()
        path.addLines(between: points)
        shape.path = path
    }

    /// 截图（cacheDisplay）和测速比较走这里，画法和图层一致。
    override func draw(_ dirtyRect: NSRect) {
        guard points.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: points[0])
        for p in points.dropFirst() { path.line(to: p) }
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }
}
