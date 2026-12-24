import AppKit
import SwipeCore

/// 画键盘、处理点击和滑动。坐标换算：键盘单位（键宽 = 1）↔ 视图点。
final class KeyboardView: NSView {
    let controller: InputController

    /// 本次滑动的轨迹（视图坐标）。轨迹画成彗星尾（见 TrailView），松手后约 0.28 秒缩没。
    /// 由 CAShapeLayer 画（显卡），主线程只更新路径。
    private var trail: [CGPoint] { trailView.points }
    private var pressedKey: Key?
    private var isSwiping = false
    private var downUnit: CGPoint?
    private var swipeUnits: [CGPoint] = []
    private var swipeTimes: [Double] = []
    /// 按下的时刻（liveClock 的时间，秒）。swipeTimes 是之后每个点距它的毫秒数。
    private var downTime: CFTimeInterval = 0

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
        glass.blendingMode = .behindWindow
        glass.state = .active
        tintView.wantsLayer = true
        addSubview(glass)
        addSubview(tintView)
        addSubview(topView)
        addSubview(keysView)
        // 地球键的语言字样在按键底图层里面（盖在底图上、轨迹下面），见 globeLabelView。
        keysView.addSubview(globeLabelView)
        keysView.addSubview(lockLabelView)
        addSubview(trailView)
        // 按键小图层（按下、浮起、删词、移动光标）在轨迹上面：浮起的键要盖住轨迹（方案 B）。
        addSubview(tilesView)
        addSubview(choiceView)
        for v in [popupBaseView, popupView] {
            addSubview(v)
            v.isHidden = true
        }
        tilesView.addSubview(liftBaseView)
        liftBaseView.isHidden = true
        addSubview(bubbleView)
        bubbleView.isHidden = true
        applyTheme()
    }

    // MARK: - 主题

    /// 现在的配色，跟随系统外观（见 KeyboardTheme）。
    private(set) var theme = KeyboardTheme.macDark
    /// 大屏模式的选项（App 从菜单设置）。
    var bigScreen = BigScreenOptions() {
        didSet {
            guard bigScreen != oldValue else { return }
            if !bigScreen.focusOn { hoverKey = nil }
            else if hoverKey == nil, let p = hoverPoint { hoverKey = hoverKeyAt(p) }
            if !bigScreen.liveTopOn { setBubble(nil) }
            prewarmGen += 1
            applyTheme()
            if bigScreen.effectiveFontScale != oldValue.effectiveFontScale {
                // 字号变了：所有画好的图都作废。
                releaseCaches()
                redrawAll()
            }
            syncKeys()
            // 浮起、放大字母这些选项决定预画哪些图（prewarmKeyTiles）。主题、字号没变时不会重画任何一层，
            // 也就没人重新排预画：比如关掉放大字母等预画停下后再打开，第一次点键只能现画。
            scheduleKeysPrewarm()
        }
    }

    /// 文字放大倍数（大屏模式的“字号”）。
    private var fontScale: CGFloat { bigScreen.effectiveFontScale }

    /// 最底下的毛玻璃，和盖在上面的底色、内描边。
    private let glass = GlassView()
    private let tintView = PassThroughView()

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        let t = KeyboardTheme.forAppearance(effectiveAppearance, highContrast: bigScreen.highContrastOn)
        let changed = t != theme
        theme = t
        glass.material = t.darkGlass ? .hudWindow : .popover
        glass.appearance = NSAppearance(named: t.darkGlass ? .darkAqua : .aqua)
        glass.isHidden = t.opaquePanel
        tintView.layer?.backgroundColor = t.panelTint.cgColor
        tintView.layer?.borderColor = t.panelBorder.cgColor
        tintView.layer?.borderWidth = t.panelBorderWidth
        trailView.color = t.trail
        if changed {
            releaseCaches()
            redrawAll()
        }
    }

    /// 毛玻璃的圆角遮罩（可拉伸的圆角矩形图）。
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    // MARK: - 分层重画
    //
    // 120 帧每帧只有 8.3 ms。2026-11-29 在真实窗口里测（外接屏 2 倍缩放、560 pt 宽）：
    // - AppKit 给图层的画布上画图比普通位图慢很多；真实使用时操作之间 CPU 已降频，整层现画按键要 7–10 ms。
    // - 在一张大位图上局部重画也不划算：图层还拿着上一张图，改一个键也要先把整张位图（几 MB）复制一份，3–7 ms。
    // 所以每层都是“完整生成一张小图交给图层”，并且尽量不在操作那一帧生成：
    // - topView：拖动条和候选栏，只有顶部那一条。
    // - keysView：按键底图，永远是“没按下任何键”的样子，按样子（大小写、符号层）缓存，切换时直接换图。
    //   中英文的底图只差地球键上的语言字样：底图在地球键那块挖空（透明），由子图层 globeLabelView 按语言补上，两种语言共用底图。
    // - tilesView：按下的键、删词时的退格键、移动光标时的空格键，各自一张键大小的小图盖在底图上。小图按状态缓存。
    // - trailView：滑动轨迹（彗星尾），CAShapeLayer 填充一条路径；尾巴随时间缩短时由它自己的定时器更新路径。
    // 浮起的键、放大字母分两层：下面是底子加投影（liftBaseView、popupBaseView，同尺寸的键共用一张图），上面只有字周围的一小块
    // （见 glyphRect）。那一块在底子不透明的范围里，本身也不透明，叠起来和整张画的逐字节一样。
    // 顶层也按内容缓存几张，候选变了重画时先铺一张不随候选变的底（topBase）。弹出的放大字母按键缓存。
    // 空闲时提前画好接下来可能要用的图（prewarmNext）：切换语言、符号层、Shift 那一帧只换图，大屏模式第一次浮起、
    // 弹出放大字母也不用现画。按键小图和放大字母按字节封顶（ImageCache）。
    // 背景是系统毛玻璃（glass）加一层半透明底色（tintView），由显卡合成。

    private lazy var keysView: PaintView = {
        // 这层的范围不含顶栏（见 keysFrame）：挪回键盘坐标再画。
        let v = PaintView { [unowned self] r in
            let f = self.keysView.frame
            NSGraphicsContext.current?.cgContext.translateBy(x: -f.minX, y: -f.minY)
            self.drawKeys(in: r.offsetBy(dx: f.minX, dy: f.minY), look: self.baseLook(self.currentLook), live: false)
            self.clearGlobeHole()
        }
        v.cachedImage = { [unowned self] scale in
            let look = self.baseKey(self.currentLook), f = self.keysView.frame
            guard let img = self.keysCache[look], img.width == PaintView.pixels(f.width, scale),
                  img.height == PaintView.pixels(f.height, scale) else { return nil }
            return img
        }
        v.didRender = { [unowned self] img in
            self.keysCache[self.baseKey(self.currentLook)] = img
            self.onFreshRender?("按键底图")
            self.scheduleKeysPrewarm()
        }
        v.name = "按键底图"
        return v
    }()
    /// 地球键那块（globeHole）：现在语言的样子，按语言缓存（globeLabelCache）。是 keysView 的子图层，
    /// 范围就是底图上挖空的那块，合起来和整张现画的底图逐像素一样（每个像素只来自其中一层）。
    private lazy var globeLabelView: PaintView = {
        let v = PaintView { [unowned self] _ in self.paintGlobeHole(look: self.currentLook) }
        v.cachedImage = { [unowned self] scale in self.globeLabelCache[self.globeLabelKey(self.currentLook.language, scale: scale)] }
        v.didRender = { [unowned self] img in
            self.globeLabelCache[self.globeLabelKey(self.currentLook.language, scale: v.scale)] = img
            self.onFreshRender?("地球键字样")
            self.scheduleKeysPrewarm()
        }
        v.name = "地球键字样"
        return v
    }()
    /// 大写锁定时盖在 Shift 键中间的一小块：大写锁定和 Shift 的底图只差这个键上的符号，共用 Shift 的底图。
    /// Shift 开着时键是不透明的，盖上去和整张现画的一样。
    private lazy var lockLabelView: PaintView = {
        let v = PaintView { [unowned self] _ in self.paintLockLabel() }
        v.cachedImage = { [unowned self] _ in self.lockLabel }
        v.didRender = { [unowned self] img in self.lockLabel = img }
        v.name = "大写锁定字样"
        return v
    }()
    private var lockLabel: CGImage?
    /// 提前画大写锁定那一小块。
    private func prewarmLockLabel(scale: CGFloat) -> Bool {
        guard usesGlobeHole, lockLabel == nil else { return false }
        lockLabel = renderLockLabel(scale: scale)
        return lockLabel != nil
    }
    private func renderLockLabel(scale: CGFloat) -> CGImage? {
        let size = lockRect.size
        guard let ctx = PaintView.makeBitmap(size: size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: size), scale: scale) { _ in self.paintLockLabel() }
        return ctx.makeImage()
    }
    private var lockRect: CGRect {
        guard let k = KeyboardLayout.keys(for: .letters).first(where: { $0.action == .shift }) else { return .zero }
        // 键中间一定不透明的方块：四边往里缩 0.3 倍圆角半径（1 - 1/√2 ≈ 0.293），再让开细边和抗锯齿。
        let s = keysView.scale, d = unit * Self.keyRadiusUnits * 0.3 + 1 + 2 / s, r = keyRect(k).insetBy(dx: d, dy: d)
        let x = (r.minX * s).rounded(.up), y = (r.minY * s).rounded(.up)
        return CGRect(x: x / s, y: y / s, width: ((r.maxX * s).rounded(.down) - x) / s, height: ((r.maxY * s).rounded(.down) - y) / s)
    }
    /// 不看现在的样子，总是画大写锁定：图层藏着时也可能画，画出来的会存进缓存。
    private func paintLockLabel() {
        guard let k = KeyboardLayout.keys(for: .letters).first(where: { $0.action == .shift }) else { return }
        let r = lockRect
        NSGraphicsContext.current?.cgContext.translateBy(x: -r.minX, y: -r.minY)
        drawKey(k, look: KeysLook(layer: .letters, shift: .locked, language: currentLook.language), state: nil, u: unit)
    }
    private func showsLockLabel(_ look: KeysLook) -> Bool { usesGlobeHole && look.shift == .locked }
    /// 底图上画的样子：大写锁定画成 Shift（见 lockLabelView）。
    private func baseLook(_ look: KeysLook) -> KeysLook {
        showsLockLabel(look) ? KeysLook(layer: look.layer, shift: .once, language: look.language) : look
    }
    private let tilesView = PassThroughView()
    private let trailView = TrailView()
    /// 顶层：拖动条和候选栏。
    private lazy var topView: PaintView = {
        let v = PaintView { [unowned self] r in
            let t0 = CACurrentMediaTime()
            defer { Self.topDrawSeconds += CACurrentMediaTime() - t0 }
            if !self.topView.drawingOnBase { self.drawTopBase() }
            self.drawCandidates(self.unit * self.fontScale)
        }
        // 拖动条、两角和两端的按钮先画好一张底（topBase），重画候选时直接铺上，只画文字。
        v.base = { [unowned self] scale in self.topBaseCache[self.topBaseKey(scale: scale)] }
        // 显示系统候选时不用缓存：画的时候要记下各候选的点击范围（systemRects）。
        v.cachedImage = { [unowned self] scale in
            if !self.topCleared, let held = self.heldSystemBar { return held }
            guard !self.showsSystem else { return nil }
            let k = self.topCacheKey(scale: scale)
            guard let img = self.clearedTop?.key == k ? self.clearedTop?.image : self.topCache[k] else { return nil }
            self.systemRects = []
            return img
        }
        v.didRender = { [unowned self] img in
            if !self.showsSystem { self.storeTop(img, for: self.topCacheKey(scale: v.scale)) }
            self.onFreshRender?(v.drewOnBase ? "顶层（铺底）" : "顶层（没有底）")
            self.scheduleKeysPrewarm()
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
    /// 按键底图缓存的键：层和 Shift（大写锁定和 Shift 是同一张）。语言只影响地球键的字样，不在底图里（见 globeLabelView）；
    /// 不挖地球键那块时（usesGlobeHole，只有截图）底图里有字样，带上语言。
    private struct BaseLook: Hashable {
        var layer: Layer
        var shift: ShiftState
        var language: String?
    }
    private func baseKey(_ look: KeysLook) -> BaseLook {
        BaseLook(layer: look.layer, shift: baseLook(look).shift, language: usesGlobeHole ? nil : look.language)
    }
    private var drawnLook: KeysLook?

    /// 符号层上没有字母键，也没有 Shift 键，Shift 不影响它的样子，统一记成“关”（少画几种底图）。
    private var currentLook: KeysLook {
        KeysLook(layer: controller.layer, shift: controller.layer == .symbols ? .off : controller.shift,
                 language: controller.currentLanguage)
    }

    // 按键底图按样子（层、Shift）缓存，中英文共用；其他常用样子在空闲时提前画好（见上面“分层重画”）。
    private var keysCache: [BaseLook: CGImage] = [:]
    /// 地球键那块按语言缓存（见 globeLabelView）。
    private var globeLabelCache: [String: CGImage] = [:]
    private func globeLabelKey(_ language: String, scale: CGFloat) -> String {
        "\(language)|\(globeHole)|\(theme.name)|\(fontScale)|\(scale)"
    }
    private var prewarmScheduled = false
    /// 停止操作（按下、拖动、松开、鼠标移动，拖动或缩放窗口结束）多久之后开始提前画图，之后每两张之间留多久（让鼠标事件插得进来）。
    /// 以前每 0.3 秒才画一张，刚显示键盘、刚切换样子后一两秒内要用的图常常还没画好
    /// （2026-11-28 真实窗口：第一次切到符号层现画底图 10 ms，掉 1–2 帧）。
    static let prewarmDelay = 0.3
    static let prewarmGap = 0.03
    /// 上一次鼠标事件（按下、拖动、松开、移动）或开始、结束拖动窗口的时间（prewarmClock 的时间）。
    private var lastInput: CFTimeInterval = 0
    /// 提前画图用的时钟和定时器。窗口里是系统时钟和主线程的 asyncAfter；测速（--bench-draw）换成虚拟时钟，
    /// 走同一套调度代码（scheduleKeysPrewarm），这样调度坏了测速也会报出来。
    /// 换时钟时，旧时钟上排着的定时器作废（init 里已经排过一次），在新时钟上重排。
    var prewarmClock = PrewarmClock() {
        didSet { prewarmScheduled = false; scheduleKeysPrewarm() }
    }
    /// 测速用：某层没用缓存、现画了一张图时调用，参数说明是哪种图（"按键底图"、"浮起的按键小图"……）。窗口里是 nil。
    var onFreshRender: ((String) -> Void)?
    /// 提前画图的“代”：键盘换了样子、主题、大屏选项就加一（见 ImageCache）。
    private var prewarmGen = 0

    /// 空闲时把接下来可能要用的图画好（见 prewarmNext），一次画一张；正在操作时往后推。
    /// 按着键盘、拖动或缩放窗口时都不画：图在主线程画，会和鼠标事件抢；缩放时尺寸一变，画好的也作废。
    /// 拖动窗口的事件不经过 begin / move / end，靠 windowDrag 判断，结束时（windowDrag 的 didSet）重新计空闲时间。
    private func scheduleKeysPrewarm(after delay: Double = KeyboardView.prewarmDelay) {
        guard !prewarmScheduled else { return }
        prewarmScheduled = true
        prewarmClock.after(delay) { [weak self] in
            guard let self else { return }
            self.prewarmScheduled = false
            guard self.window?.isVisible == true || self.prewarmClock.windowless else { return }
            let idle = self.prewarmClock.now() - self.lastInput
            if self.downUnit != nil || self.windowDrag != nil { self.scheduleKeysPrewarm(); return }
            if idle < Self.prewarmDelay { self.scheduleKeysPrewarm(after: max(Self.prewarmGap, Self.prewarmDelay - idle)); return }
            if self.prewarmNext() {
                self.prewarmClock.didPrewarm()
                self.scheduleKeysPrewarm(after: Self.prewarmGap)
            }
        }
    }

    /// 画一张还没画好的图，按用得到的先后：
    /// 1. 切换语言那一帧要用的：同样层、同样 Shift 的底图（Shift 开着时也切得过去）和小写的底图（中英文共用），
    ///    各语言地球键那块的图；
    ///    顶层不随候选变的底（topBase，之后每次出候选都用）；候选清空后的候选栏；地球键按下、松开后的小图（大屏模式是浮起的样子，带投影，现画最贵）。
    /// 2. 当前语言点一下就到的：另一层（字母层上是符号层）的底图，大屏模式（浮起）下符号层切换键浮起、浮起时按下的小图，
    ///    和松开后光标下那个键的这两种小图（马上切回来也不用现画）；小写、Shift 的底图和 Shift 键的这几张小图；
    ///    符号层的底图；大写锁定那一小块（见 lockLabelView）。
    /// 3. 大屏模式：当前样子每个键浮起的小图，点字符键弹出的放大字母，其他键浮起时按下的小图。
    ///    按键小图、放大字母各有字节上限（见 tileBudget），放不下就不画。
    /// 都画好了返回 false。
    @discardableResult
    private func prewarmNext() -> Bool {
        let scale = keysView.scale
        let cur = currentLook
        let others = controller.languages.map(\.label).filter { $0 != cur.language }
        tileCache.budget = tileBudget
        popupCache.budget = popupBudget
        func looks(_ ls: [KeysLook]) -> Bool {
            guard let look = ls.first(where: { keysCache[baseKey($0)] == nil }), let img = renderKeys(look: look, scale: scale) else { return false }
            keysCache[baseKey(look)] = img
            return true
        }
        if looks([cur, KeysLook(layer: .letters, shift: .off, language: cur.language)]) { return true }
        if prewarmGlobeLabels([cur.language] + others, scale: scale) { return true }
        if prewarmTopBase(scale: scale) { return true }
        if prewarmClearedTop(scale: scale) { return true }
        if prewarmGlobeTiles(others: others, scale: scale) { return true }
        let lang = cur.language
        // 符号层来回比 Shift 常用：先画它的底图和小图，再画 Shift 的。
        if looks([layerToggled(cur)]) { return true }
        if prewarmToggleTiles(.toggleLayer, scale: scale) { return true }
        if looks([KeysLook(layer: .letters, shift: .off, language: lang), KeysLook(layer: .letters, shift: .once, language: lang)]) { return true }
        if prewarmToggleTiles(.shift, scale: scale) { return true }
        if looks([KeysLook(layer: .symbols, shift: .off, language: lang)]) { return true }
        if prewarmLockLabel(scale: scale) { return true }
        return prewarmKeyTiles(scale: scale)
    }

    /// 点一下符号层切换键之后的样子。
    private func layerToggled(_ look: KeysLook) -> KeysLook {
        look.layer == .letters ? KeysLook(layer: .symbols, shift: .off, language: look.language)
                               : KeysLook(layer: .letters, shift: controller.shift, language: look.language)
    }

    /// 候选清空后的候选栏（切换语言时用）。系统候选的点击范围不能被这次画图改掉，画完恢复。
    private func prewarmClearedTop(scale: CGFloat) -> Bool {
        topCleared = true
        defer { topCleared = false }
        let k = topCacheKey(scale: scale)
        guard clearedTop?.key != k else { return false }
        let rects = systemRects
        defer { systemRects = rects }
        guard let img = topView.render(scale: scale) else { return false }
        clearedTop = (k, img)
        return true
    }

    /// 地球键的小图：按下（光标停在上面时是浮起并按下），松开后换成另一种语言的样子（浮起时）。
    private func prewarmGlobeTiles(others: [String], scale: CGFloat) -> Bool {
        let cur = currentLook
        guard let globe = KeyboardLayout.keys(for: cur.layer).first(where: { $0.action == .globe }) else { return false }
        let lifted = bigScreen.focusOn
        var jobs: [(Key, TileState, KeysLook)] = [(globe, TileState(lifted: lifted, pressed: true), cur)]
        if lifted {
            jobs.append((globe, TileState(lifted: true), cur))
            for o in others {
                let look = KeysLook(layer: cur.layer, shift: cur.shift, language: o)
                jobs += [(globe, TileState(lifted: true), look), (globe, TileState(lifted: true, pressed: true), look)]
            }
        } else {
            for o in others { jobs.append((globe, TileState(pressed: true), KeysLook(layer: cur.layer, shift: cur.shift, language: o))) }
        }
        return prewarmTiles(jobs, scale: scale)
    }

    /// 大屏模式（浮起）：Shift、符号层切换键浮起、浮起时按下的小图，松开后（换了样子）光标下那个键浮起、浮起时按下的小图
    /// （2026-11-28 真实窗口：第一次浮起“123”“ABC”“⇧”各现画 3.7–5 ms）。
    private func prewarmToggleTiles(_ action: KeyAction, scale: CGFloat) -> Bool {
        guard bigScreen.focusOn else { return false }
        let cur = currentLook
        var jobs: [(Key, TileState, KeysLook)] = []
        for key in KeyboardLayout.keys(for: cur.layer) where key.action == action {
            // Shift：按一下是 Shift（开着时是关），双击的大写锁定少用，不提前画。
            let after = action == .toggleLayer ? layerToggled(cur)
                                               : KeysLook(layer: .letters, shift: cur.shift == .off ? .once : .off, language: cur.language)
            jobs += [(key, TileState(lifted: true), cur), (key, TileState(lifted: true, pressed: true), cur)]
            if let k2 = KeyboardLayout.key(at: key.center, layer: after.layer) {
                jobs += [(k2, TileState(lifted: true), after), (k2, TileState(lifted: true, pressed: true), after)]
            }
        }
        return prewarmTiles(jobs, scale: scale)
    }

    /// 大屏模式：当前样子每个键浮起的小图，点字符键弹出的放大字母，其他键浮起时按下的小图
    /// （弹出放大字母时按下的键不浮起，只是按下的小图，很便宜）。2026-11-28 真实窗口：第一次浮起一个键现画 3.7–5 ms，
    /// 第一次弹出放大字母 3.3–3.7 ms。
    private func prewarmKeyTiles(scale: CGFloat) -> Bool {
        let cur = currentLook
        // 先字母，再功能键和标点，数字最后（放不下时少画的是不常用的）。
        func rank(_ k: Key) -> Int { k.isLetter ? 0 : (k.label.allSatisfy(\.isNumber) ? 2 : 1) }
        let keys = KeyboardLayout.keys(for: cur.layer).enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        if bigScreen.focusOn, prewarmTiles(keys.map { ($0, TileState(lifted: true), cur) }, scale: scale) { return true }
        if bigScreen.popupOn, prewarmPopups(keys, look: cur, scale: scale) { return true }
        guard bigScreen.focusOn else { return false }
        let pressable = keys.filter { !(bigScreen.popupOn && $0.isChar) }
        return prewarmTiles(pressable.map { ($0, TileState(lifted: true, pressed: true), cur) }, scale: scale)
    }

    /// 按字节估一张图（每行按 64 字节对齐，宁大勿小）。
    private static func estimatedBytes(_ size: CGSize, scale: CGFloat) -> Int {
        (PaintView.pixels(size.width, scale) * 4 + 63) / 64 * 64 * PaintView.pixels(size.height, scale)
    }

    /// 画 jobs 里第一张还没缓存的按键小图。放不下（字节上限，只能挤掉上一代的图）就算画完，返回 false。
    private func prewarmTiles(_ jobs: [(Key, TileState, KeysLook)], scale: CGFloat) -> Bool {
        for (key, st, look) in jobs {
            let rect = tileRect(for: key, st, look)
            let k = imageKey(key, st, look, rect: rect, scale: scale)
            guard !tileCache.contains(k) else { continue }
            guard tileCache.fits(Self.estimatedBytes(rect.size, scale: scale), gen: prewarmGen),
                  let img = renderTile(key, st, look, rect: rect, scale: scale) else { return false }
            return tileCache.storePrewarmed(img, for: k, gen: prewarmGen)
        }
        return false
    }

    /// 画第一张还没缓存的放大字母。放不下就算画完，返回 false。
    private func prewarmPopups(_ keys: [Key], look: KeysLook, scale: CGFloat) -> Bool {
        for key in keys where key.isChar {
            let frame = popupFrame(for: key, look: look), k = imageKey(key, nil, look, rect: frame, scale: scale)
            guard !popupCache.contains(k) else { continue }
            guard popupCache.fits(Self.estimatedBytes(frame.size, scale: scale), gen: prewarmGen),
                  let img = renderPopup(key, look: look, frame: frame, scale: scale) else { return false }
            return popupCache.storePrewarmed(img, for: k, gen: prewarmGen)
        }
        return false
    }

    /// 离屏画一张某种样子的按键底图（范围、格式、色彩空间和 keysView 现画的一致，地球键那块挖空）。
    /// hole 为 false 时不挖（测速比较用）。
    private func renderKeys(look: KeysLook, scale: CGFloat, hole: Bool = true) -> CGImage? {
        let f = keysView.frame
        guard let ctx = PaintView.makeBitmap(size: f.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: f.size), scale: scale) { r in
            NSGraphicsContext.current?.cgContext.translateBy(x: -f.minX, y: -f.minY)
            self.drawKeys(in: r.offsetBy(dx: f.minX, dy: f.minY), look: hole ? self.baseLook(look) : look, live: false)
            if hole { self.clearGlobeHole() }
        }
        return ctx.makeImage()
    }

    /// 底图上挖空、由 globeLabelView 补上的那块（视图坐标，对齐到整像素）：地球键本身，顶边往下让出上一排键投影的余量。
    /// 只有地球键的字样随语言变；左右两个键（符号层切换键、空格）和下面（键盘边）在各层、各种 Shift 下都一样，
    /// 上一排的键随层和 Shift 变（Shift 键的底色、符号层的标点键），它们的投影伸出键最多 keyShadowMargin，所以让开。
    /// 这样这块只随语言变，按语言缓存就够。测速（keysTrimMismatchForBench）逐字节检查拼起来和整张现画的一样。
    private var globeHole: CGRect {
        guard let globe = KeyboardLayout.keys(for: .letters).first(where: { $0.action == .globe }) else { return .zero }
        let r = keyRect(globe)
        let top = r.minY + Self.keyShadowMargin + 1
        let s = keysView.scale
        let px = CGRect(x: r.minX * s, y: top * s, width: r.width * s, height: (r.maxY - top) * s).integral
        return CGRect(x: px.minX / s, y: px.minY / s, width: px.width / s, height: px.height / s)
    }

    /// 在现在的画布（视图坐标）上把地球键那块清成透明（不挖的时候什么都不做）。
    private func clearGlobeHole() {
        guard usesGlobeHole else { return }
        NSGraphicsContext.current?.cgContext.clear(globeHole)
    }

    /// 底图挖不挖地球键那块：和 keysFrame 裁不裁顶栏一样，高度不是整数 pt 时（只有截图 --snapshot）不挖，
    /// 地球键那块的子图层藏起来。那时截图（cacheDisplay 合成各层的图）里两层的接缝落在半个像素上，
    /// 那一行像素和整张底图差一点（2026-12-12 实测一行、约 190 像素）。截图不用缓存，不挖也不费内存。
    private var usesGlobeHole: Bool { bounds.height == bounds.height.rounded() }

    /// 画地球键那块（画布的原点在 globeHole 的左上角）：和整张底图一样按顺序画碰得到这块的键，只留这块里的像素。
    private func paintGlobeHole(look: KeysLook) {
        let hole = globeHole
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.translateBy(x: -hole.minX, y: -hole.minY)
        ctx.clip(to: hole)
        for key in KeyboardLayout.keys(for: look.layer)
        where keyRect(key).insetBy(dx: -Self.keyShadowMargin - 1, dy: -Self.keyShadowMargin - 1).intersects(hole) {
            drawKey(key, look: look, state: nil, u: unit)
        }
    }

    /// 离屏画一张地球键那块的图（和 globeLabelView 现画的一样）。
    private func renderGlobeLabel(look: KeysLook, scale: CGFloat) -> CGImage? {
        let hole = globeHole
        guard let ctx = PaintView.makeBitmap(size: hole.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: hole.size), scale: scale) { _ in self.paintGlobeHole(look: look) }
        return ctx.makeImage()
    }

    /// 画 langs 里第一种还没缓存的地球键那块。
    private func prewarmGlobeLabels(_ langs: [String], scale: CGFloat) -> Bool {
        guard usesGlobeHole else { return false }
        let cur = currentLook
        guard let lang = langs.first(where: { globeLabelCache[globeLabelKey($0, scale: scale)] == nil }),
              let img = renderGlobeLabel(look: KeysLook(layer: cur.layer, shift: cur.shift, language: lang), scale: scale) else { return false }
        globeLabelCache[globeLabelKey(lang, scale: scale)] = img
        return true
    }

    /// 测速用：模拟收起再显示键盘（缓存全清，整块重画）。
    func reshowForBench() {
        releaseForHide()
        prepareToShow()
    }

    /// 测速用：按键底图层去掉了上面的顶栏区域（keysFrame），并挖掉地球键那块（globeHole，由 globeLabelView 按语言补上）。
    /// 检查两层拼起来和以前整块键盘大小的整张图一样：在整块键盘大小的位图上画，返回不一样的像素数——范围外不透明度不为 0
    /// 的像素，加上范围内和“底图 + 地球键那块”逐字节不同的像素。漏画检查 staleForBench 允许每个通道差 8，淡的投影边被裁掉、
    /// 拼接差 1 它看不出来。每种语言的小写、Shift、大写锁定、符号层。
    /// 另外逐字节比较两种语言的整张底图：不同的像素必须都在 globeHole 里（中英文共用底图的前提），在外面的也计入。
    /// verbose 时打印两种语言不同的像素数和范围。
    func keysTrimMismatchForBench(verbose: Bool = false) -> Int {
        let s = keysView.scale
        var n = 0
        let hole = globeHole, f = keysView.frame
        /// 底图和地球键那块按窗口里的层次拼成一张 keysFrame 大小的图。
        func composite(_ look: KeysLook) -> CGImage? {
            guard let base = renderKeys(look: look, scale: s), let label = renderGlobeLabel(look: look, scale: s),
                  let ctx = PaintView.makeBitmap(size: f.size, scale: s, colorSpace: nil) else { return nil }
            ctx.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
            ctx.draw(label, in: CGRect(x: ((hole.minX - f.minX) * s).rounded(), y: ((f.maxY - hole.maxY) * s).rounded(),
                                       width: CGFloat(label.width), height: CGFloat(label.height)))
            if showsLockLabel(look), let lock = renderLockLabel(scale: s) {
                let r = lockRect
                ctx.draw(lock, in: CGRect(x: ((r.minX - f.minX) * s).rounded(), y: ((f.maxY - r.maxY) * s).rounded(),
                                          width: CGFloat(lock.width), height: CGFloat(lock.height)))
            }
            return ctx.makeImage()
        }
        /// 在 canvas 上画，和 actual（范围是 inner）比较。两个范围都在整像素上。
        func compare(_ actual: CGImage?, inner: CGRect, canvas: CGRect, _ draw: () -> Void) {
            guard let actual, let ctx = PaintView.makeBitmap(size: canvas.size, scale: s, colorSpace: nil) else { n += 1; return }
            PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: canvas.size), scale: s) { _ in
                NSGraphicsContext.current?.cgContext.translateBy(x: -canvas.minX, y: -canvas.minY)
                draw()
            }
            guard let data = ctx.data, let ad = actual.dataProvider?.data, let pa = CFDataGetBytePtr(ad) else { n += 1; return }
            let p = data.assumingMemoryBound(to: UInt8.self)
            let x0 = Int(((inner.minX - canvas.minX) * s).rounded()), y0 = Int(((inner.minY - canvas.minY) * s).rounded())
            guard actual.width <= ctx.width - x0, actual.height <= ctx.height - y0 else { n += actual.width * actual.height; return }
            for y in 0..<ctx.height {
                for x in 0..<ctx.width {
                    let i = y * ctx.bytesPerRow + x * 4
                    let ax = x - x0, ay = y - y0
                    if ax >= 0, ay >= 0, ax < actual.width, ay < actual.height {
                        let j = ay * actual.bytesPerRow + ax * 4
                        if p[i] != pa[j] || p[i + 1] != pa[j + 1] || p[i + 2] != pa[j + 2] || p[i + 3] != pa[j + 3] { n += 1 }
                    } else if p[i + 3] != 0 { n += 1 }
                }
            }
        }
        let langs = controller.languages.map(\.label)
        // 地球键那块只按语言缓存：同一种语言在各层、各种 Shift 下画出来要逐字节一样。
        for lang in langs {
            let looks = [(Layer.letters, ShiftState.off), (.letters, .once), (.letters, .locked), (.symbols, .off)]
                .compactMap { renderGlobeLabel(look: KeysLook(layer: $0.0, shift: $0.1, language: lang), scale: s) }
            guard looks.count == 4, let first = looks.first else { n += 1; continue }
            for img in looks.dropFirst() {
                let d = PaintView.exactDiffPixels(first, img)
                if d != 0 { print("  地球键那块（\(lang)）随层或 Shift 变了：\(d) 像素"); n += d }
            }
        }
        for (layer, shift) in [(Layer.letters, ShiftState.off), (.letters, .once), (.letters, .locked), (.symbols, .off)] {
            var full: [CGImage] = []
            for lang in langs {
                let look = KeysLook(layer: layer, shift: shift, language: lang)
                compare(composite(look), inner: f, canvas: bounds) { self.drawKeys(in: self.bounds, look: look, live: false) }
                if let img = renderKeys(look: look, scale: s, hole: false) { full.append(img) } else { n += 1 }
            }
            // 两种语言的整张底图：不同的像素都应在 globeHole 里。
            guard full.count == langs.count, let a = full.first else { continue }
            let hx = Int(((hole.minX - f.minX) * s).rounded()), hy = Int(((hole.minY - f.minY) * s).rounded())
            let hw = Int((hole.width * s).rounded()), hh = Int((hole.height * s).rounded())
            for b in full.dropFirst() {
                guard let da = a.dataProvider?.data, let db = b.dataProvider?.data, a.width == b.width, a.height == b.height,
                      a.bytesPerRow == b.bytesPerRow, let pa = CFDataGetBytePtr(da), let pb = CFDataGetBytePtr(db) else { n += 1; continue }
                var diff = 0, outside = 0
                var box = (x0: Int.max, y0: Int.max, x1: -1, y1: -1)
                for y in 0..<a.height {
                    for x in 0..<a.width {
                        let i = y * a.bytesPerRow + x * 4
                        guard pa[i] != pb[i] || pa[i + 1] != pb[i + 1] || pa[i + 2] != pb[i + 2] || pa[i + 3] != pb[i + 3] else { continue }
                        diff += 1
                        box = (min(box.x0, x), min(box.y0, y), max(box.x1, x), max(box.y1, y))
                        if x < hx || y < hy || x >= hx + hw || y >= hy + hh { outside += 1 }
                    }
                }
                n += outside
                if verbose || outside > 0 {
                    print("  两种语言的底图（\(layer)、Shift \(shift)）：\(diff) 像素不同，范围 x \(box.x0)–\(box.x1)、y \(box.y0)–\(box.y1)；"
                          + "挖空的地球键那块 x \(hx)–\(hx + hw - 1)、y \(hy)–\(hy + hh - 1)，在外面的 \(outside) 像素")
                }
            }
        }
        return n
    }

    /// 测速用：浮起的键、放大字母拆成“底子 + 字那一小块”（glyphRect）叠起来，和在一张大画布上整个画的逐字节比较，返回不同的像素数。
    /// 现在的主题、字号下，每个键浮起、浮起时按下，每个字符键的放大字母；小写、Shift、大写锁定、符号层，两种语言（只有地球键不同）。
    /// 另外检查底子裁掉的边都是全透明。checked 加上比较过的图数，layered 是其中分了层的。
    func liftLayersMismatchForBench(checked: inout Int, layered layeredCount: inout Int) -> Int {
        let s = keysView.scale
        var n = 0, bases: Set<ShadowBase.ID> = []
        func compare(_ name: String, _ kind: ShadowBase.Kind, _ block: CGRect, _ img: CGImage?, _ rect: CGRect, _ draw: () -> Void) {
            autoreleasepool {
                let b = shadowBase(kind, in: block, scale: s)
                // 比底子大一圈、对齐到整像素的画布。
                let canvas = CGRect(x: b.frame.minX - 20 / s, y: b.frame.minY - 20 / s, width: b.frame.width + 40 / s, height: b.frame.height + 40 / s)
                guard let img, let whole = PaintView.makeBitmap(size: canvas.size, scale: s, colorSpace: nil),
                      let parts = PaintView.makeBitmap(size: canvas.size, scale: s, colorSpace: nil) else { n += 1; return }
                PaintView.draw(in: whole, rect: CGRect(origin: .zero, size: canvas.size), scale: s) { _ in
                    NSGraphicsContext.current?.cgContext.translateBy(x: -canvas.minX, y: -canvas.minY)
                    draw()
                }
                func put(_ i: CGImage, _ f: CGRect) {
                    parts.draw(i, in: CGRect(x: ((f.minX - canvas.minX) * s).rounded(), y: ((canvas.maxY - f.maxY) * s).rounded(),
                                             width: CGFloat(i.width), height: CGFloat(i.height)))
                }
                let layered = rect != b.frame
                if layered {
                    guard let base = shadowBaseCache[b.id] else { n += 1; return }
                    put(base, b.frame)
                }
                put(img, rect)
                guard let x = whole.makeImage(), let y = parts.makeImage() else { n += 1; return }
                // 分层的要逐字节一样；整张画的（浮起时按下）描边的抗锯齿随画布位置有个别像素差 1。
                let d = layered ? PaintView.exactDiffPixels(x, y) : PaintView.diffPixels(x, y, tolerance: 1)
                if d > 0 { print("  \(name) 分层后差 \(d) 像素") }
                n += d
                checked += 1
                if layered { layeredCount += 1 }
                // 每种底子查一次裁掉的边。
                if bases.insert(b.id).inserted {
                    guard let full = paintShadowBase(b, scale: s, colorSpace: nil), let p = full.data?.assumingMemoryBound(to: UInt8.self) else { n += 1; return }
                    for y in 0..<full.height {
                        for x in 0..<full.width where p[y * full.bytesPerRow + x * 4 + 3] != 0 && !b.crop.contains(CGPoint(x: x, y: y)) { n += 1 }
                    }
                }
            }
        }
        for look in [(Layer.letters, ShiftState.off), (.letters, .once), (.letters, .locked), (.symbols, .off)]
            .flatMap({ l in controller.languages.map { KeysLook(layer: l.0, shift: l.1, language: $0.label) } }) {
            for key in KeyboardLayout.keys(for: look.layer) where key.action == .globe || look.language == controller.languages[0].label {
                for st in [TileState(lifted: true), TileState(lifted: true, pressed: true)] {
                    let rect = tileRect(for: key, st, look)
                    compare("\(key.label) \(st)（\(look.layer)、Shift \(look.shift)）", .lift, liftRect(key), renderTile(key, st, look, rect: rect, scale: s), rect) {
                        self.drawKey(key, look: look, state: st, u: self.unit)
                    }
                }
                guard key.isChar else { continue }
                let f = popupFrame(for: key, look: look)
                compare("\(key.label) 放大字母（\(look.layer)、Shift \(look.shift)）", .popup, popupHead(for: key), renderPopup(key, look: look, frame: f, scale: s), f) { self.drawPopup(for: key, look: look) }
            }
        }
        return n
    }

    /// 测速用：缓存占的内存。total 是所有缓存的图（含顶层按内容缓存的几张、候选清空后的候选栏、键的底子），门禁 draw_cache_mb 用。
    var cacheBytesForBench: (keys: Int, tiles: Int, popups: Int, topBase: Int, keyboard: Int, tileCount: Int, popupCount: Int, total: Int) {
        func sum<K>(_ d: [K: CGImage]) -> Int { d.values.reduce(0) { $0 + imageBytes($1) } }
        let keys = sum(keysCache), topBase = sum(topBaseCache)
        let total = keys + tileCache.bytes + popupCache.bytes + topBase + sum(topCache) + (clearedTop.map { imageBytes($0.image) } ?? 0)
            + sum(keyBaseCache) + sum(shadowBaseCache) + sum(globeLabelCache) + (lockLabel.map(imageBytes) ?? 0)
        return (keys, tileCache.bytes, popupCache.bytes, topBase,
                PaintView.pixels(bounds.width, keysView.scale) * PaintView.pixels(bounds.height, keysView.scale) * 4, tileCache.count, popupCache.count, total)
    }

    /// 测速用：顶层铺底生成的图和整个现画的逐字节比较（现在的状态和候选清空后的状态），返回不同的像素数。
    /// 没有铺上底（底没画好、尺寸不对）返回 -1。
    func topBaseMismatchForBench() -> Int {
        let scale = topView.scale
        while prewarmTopBase(scale: scale) {}
        var n = 0
        for cleared in [false, true] {
            topCleared = cleared
            defer { topCleared = false }
            let rects = systemRects
            let base = topView.base
            guard topView.base?(scale) != nil, let a = topView.render(scale: scale) else { return -1 }
            topView.base = nil
            let b = topView.render(scale: scale)
            topView.base = base
            systemRects = rects
            guard let b, let da = a.dataProvider?.data, let db = b.dataProvider?.data,
                  a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow else { return -1 }
            let pa = CFDataGetBytePtr(da)!, pb = CFDataGetBytePtr(db)!
            for y in 0..<a.height {
                let row = y * a.bytesPerRow
                for i in stride(from: row, to: row + a.width * 4, by: 4)
                where pa[i] != pb[i] || pa[i + 1] != pb[i + 1] || pa[i + 2] != pb[i + 2] || pa[i + 3] != pb[i + 3] { n += 1 }
            }
        }
        return n
    }

    /// 测速用：现在缓存里这种样子的底图和现画的比较（没有缓存时返回 nil）。
    /// 能发现“画按键时读了样子以外的状态”：那样缓存的图会和现画的不一样。
    func staleKeysCachePixels() -> Int? {
        let scale = keysView.scale
        guard let cached = keysCache[baseKey(currentLook)], let fresh = renderKeys(look: currentLook, scale: scale) else { return nil }
        return PaintView.diffPixels(cached, fresh)
    }

    private static var dumped = false

    /// 测速用：窗口里每帧做的事——有待重画的层生成新图。
    func commitForBench() {
        if !choiceView.isHidden && choiceView.isDirty { choiceView.updateLayer() }
        for v in [topView, keysView, globeLabelView, lockLabelView, popupBaseView, popupView, bubbleView] + tilesView.subviews.compactMap({ $0 as? PaintView }) where v.isDirty { v.updateLayer() }
    }

    /// 测速用：把各层都标成要重画（窗口换到倍数不同的屏幕时 AppKit 会这样做）。
    func markAllDirtyForBench() {
        if expanded { choiceView.needsDisplay = true }
        for v in [topView, keysView, globeLabelView, lockLabelView, popupBaseView, popupView, bubbleView] + tilesView.subviews.compactMap({ $0 as? PaintView }) { v.needsDisplay = true }
    }

    /// 测速用：各层图层里的图和这一层现在需要的像素尺寸、倍数不一样的，返回说明。
    /// checkGrid 为 true 时还检查图层范围落在当前倍数的整像素上（不然图被拉伸）。
    func layerSizeMismatchForBench(checkGrid: Bool) -> [String] {
        let s = keysView.scale
        var views: [PaintView] = [topView, keysView] + tilesView.subviews.compactMap { $0 as? PaintView }.filter { !$0.isHidden }
        for v in [globeLabelView, lockLabelView] where !v.isHidden { views.append(v) }
        for v in [popupBaseView, popupView] where !v.isHidden { views.append(v) }
        if !bubbleView.isHidden { views.append(bubbleView) }
        var bad: [String] = []
        for v in views {
            let f = v.convert(v.bounds, to: self)
            guard let c = v.layer?.contents else { bad.append("\(v.name) 没有图"); continue }
            let img = c as! CGImage
            let w = PaintView.pixels(f.width, s), h = PaintView.pixels(f.height, s)
            if img.width != w || img.height != h || v.layer?.contentsScale != s {
                bad.append("\(v.name) 的图 \(img.width)×\(img.height)（倍数 \(v.layer?.contentsScale ?? 0)），应为 \(w)×\(h)（倍数 \(s)）")
            }
            if checkGrid, [f.minX, f.minY, f.width, f.height].contains(where: { abs($0 * s - ($0 * s).rounded()) > 1e-6 }) {
                bad.append("\(v.name) 的范围 \(f) 不在 \(s) 倍的整像素上")
            }
        }
        return bad
    }

    /// 松手测速专用：核对顶层实际提交的位图，并确认有候选的图与空候选的图有区别。
    func candidatesPaintedForBench() -> Bool {
        guard !barCandidates.isEmpty, let contents = topView.layer?.contents,
              CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return false }
        let shown = contents as! CGImage
        let scale = topView.scale
        func render() -> CGImage? {
            guard let ctx = PaintView.makeBitmap(size: topView.bounds.size, scale: scale, colorSpace: nil) else { return nil }
            PaintView.draw(in: ctx, rect: topView.bounds, scale: scale) { _ in
                self.drawTopBase()
                self.drawOwnCandidates(self.unit * self.fontScale, in: self.mainRow, small: false)
            }
            return ctx.makeImage()
        }
        guard let expected = render(), PaintView.diffPixels(shown, expected) == 0 else { return false }
        topCleared = true
        defer { topCleared = false }
        guard let blank = render() else { return false }
        return PaintView.diffPixels(shown, blank) > 0
    }

    /// 测速用：整块重画（第一次显示、缩放松手，没有缓存时）的耗时，毫秒。
    func fullRenderForBench() -> Double {
        let t = CACurrentMediaTime()
        _ = topView.render(scale: topView.scale)
        let t1 = CACurrentMediaTime()
        _ = renderKeys(look: currentLook, scale: keysView.scale)
        if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil {
            print(String(format: "  整块：顶层 %.2f ms，按键底图 %.2f ms", (t1 - t) * 1000, (CACurrentMediaTime() - t1) * 1000))
        }
        return (CACurrentMediaTime() - t) * 1000
    }

    /// 测速用：把“屏幕上显示的”（各层图层里的图拼起来，加上轨迹路径）和现在的状态整块现画比较，
    /// 返回差别明显的像素数。不是 0 说明有该更新的图没更新（如按下的键松开后还亮着、候选变了没重画）。
    func staleForBench() -> Int {
        let scale = keysView.scale
        guard let shown = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: nil),
              let fresh = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: nil) else { return -1 }
        blitLayers(into: shown, scale: scale)
        PaintView.draw(in: fresh, rect: bounds, scale: scale) { r in
            self.drawTopBase()
            self.drawCandidates(self.unit * self.fontScale)
            if self.expanded { self.drawChoicePanel(); return }
            self.drawKeys(in: r, look: self.currentLook, live: false)
            self.trailView.draw(r)
            self.drawKeyTiles(in: r, look: self.currentLook)
            if let k = self.popupKey { self.drawPopup(for: k, look: self.currentLook) }
            if let b = self.bubbleText { self.drawBubble(b, at: self.bubbleRect) }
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

    /// 各层图层里现在的图按窗口里的层次拼到 shown 上（shown 和整个视图一样大）：顶层、按键底图、轨迹、按键小图层、
    /// 放大字母、气泡。漏画检查（staleForBench）和截图 SNAP_LAYERS 用。
    private func blitLayers(into shown: CGContext, scale: CGFloat) {
        func blit(_ v: NSView) {
            guard let c = v.layer?.contents else { return }
            let img = c as! CGImage
            let f = v.convert(v.bounds, to: self)
            shown.draw(img, in: CGRect(x: f.minX * scale, y: (bounds.height - f.maxY) * scale,
                                       width: CGFloat(img.width), height: CGFloat(img.height)))
        }
        blit(topView)
        if !choiceView.isHidden { blit(choiceView); return }
        blit(keysView)
        for v in [globeLabelView, lockLabelView] where !v.isHidden { blit(v) }
        PaintView.draw(in: shown, rect: bounds, scale: scale, clear: false) { _ in self.trailView.drawLayerState() }
        for t in tilesView.subviews where !t.isHidden { blit(t) }
        for v in [popupBaseView, popupView] where !v.isHidden { blit(v) }
        if !bubbleView.isHidden { blit(bubbleView) }
    }

    /// 截图（SNAP_LAYERS）：先像窗口里每帧那样生成各层的图，再按窗口里的层次拼起来（不走 cacheDisplay 现画），
    /// 下面填截图的底色。比较改动前后图层里实际显示的内容用。
    func layersSnapshot() -> NSBitmapImageRep? {
        needsDisplay = true   // 窗口里 controller.onChange 会这样同步各层；截图的 controller 没接
        commitForBench()
        let scale = keysView.scale
        guard let ctx = PaintView.makeBitmap(size: bounds.size, scale: scale, colorSpace: nil) else { return nil }
        PaintView.draw(in: ctx, rect: bounds, scale: scale) { _ in
            self.theme.snapshotFill.setFill()
            NSBezierPath(roundedRect: self.bounds, xRadius: self.unit * Self.windowRadiusUnits, yRadius: self.unit * Self.windowRadiusUnits).fill()
        }
        blitLayers(into: ctx, scale: scale)
        return ctx.makeImage().map { NSBitmapImageRep(cgImage: $0) }
    }

    /// 收起键盘时：取消正在进行的手势，释放缓存的图和各层正在显示的图（大屏上每张十几 MB）。再显示前调用 prepareToShow。
    func releaseForHide() {
        expansion = nil
        syncChoicePanel()
        cancelGesture()
        releaseCaches()
        for v in [topView, keysView, globeLabelView, lockLabelView, popupBaseView, popupView, bubbleView] { v.layer?.contents = nil }
        for (_, t) in tiles { t.view.removeFromSuperview() }
        tiles = [:]
        setBubble(nil)
        hoverKey = nil
        hoverButton = nil
    }

    /// 收起时还按着键盘（滑动、删词、移动光标、拖动窗口、按着隐藏按钮）：之后视图可能收不到松手，
    /// 不取消的话 downUnit 一直留着，重新显示后空闲预画一直往后推，按下的键、放大字母也还在。
    /// 和松手取消一样不出字：滑动不交给识别，点击不出字；删词不删，移动光标已经移了的不动。
    /// 删词和松手走同一个收尾（finishDelete）：清掉删词目标、作废迟到的预览；只有焦点还在原来的 App、
    /// 选区不是空的才发取消选区的按键。
    /// 迟到的实时首选结果（strokeSerial 对不上）不再显示；之后才收到的松手（end 看 downUnit）什么都不做。
    private func cancelGesture() {
        if downUnit != nil, deleteMode { finishDelete(commit: false) }
        // 轨迹清掉，包括松手后还在缩的（收起后定时器不用再跑）。
        trailView.clear()
        clearGesture()
        swipeUnits = []
        swipeTimes = []
        if deletePreview != nil { deletePreview = nil }
        hidePressed = false
        // 缩放中收起：和松手一样收尾（窗口设成最终大小、去掉快照）。
        // 移动中收起：放弃这次移动（不保存位置；松手轮询、排队的甩出判断作废，不会把之后重新展开的键盘收起成小图标）。
        if windowDrag == .resize {
            (window as? KeyboardPanel)?.dragEnd(at: NSEvent.mouseLocation, time: ProcessInfo.processInfo.systemUptime)
        } else if windowDrag == .move {
            (window as? KeyboardPanel)?.cancelMove()
        }
        if windowDrag != nil { windowDrag = nil }
    }

    /// 显示前整块重画（收起时清掉了各层的图）。
    func prepareToShow() { redrawAll() }

    /// 释放缓存的图（缩放、换主题、字号时作废）。
    func releaseCaches() {
        discardSystemBar()
        keysCache = [:]
        globeLabelCache = [:]
        lockLabel = nil
        tileCache.removeAll()
        popupCache.removeAll()
        topBaseCache = [:]
        topBaseOrder = []
        prewarmGen += 1
        topCache = [:]
        topCacheOrder = []
        clearedTop = nil
        symbolCache = [:]
        keyBaseCache = [:]
        shadowBaseCache = [:]
        inkCache = [:]
        fontCache = [:]
        globeIcon = nil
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

    /// 大屏模式：光标所在的键（浮起）。删词、移动光标时不显示。
    private var hoverKey: Key?
    private var liftedKey: Key? {
        guard bigScreen.focusOn, !deleteMode, !cursorMode, hoverKey != popupKey else { return nil }
        return hoverKey
    }

    /// 变了样子的键的状态（按键小图层画什么）。画小图层只看这里和样子，不读视图的其他状态，
    /// 所以能按状态缓存，也能提前画好还没出现的状态（如切换语言后浮起的地球键）。
    private struct TileState: Hashable, CustomStringConvertible {
        var lifted = false
        var pressed = false
        /// 滑动删词中的退格键：要删的词数。
        var deleteCount: Int?
        /// 移动光标中的空格键。
        var cursor = false
        var firstCandidate: String?
        var description: String {
            var parts: [String] = []
            if lifted { parts.append("浮起") }
            if pressed { parts.append("按下") }
            if let n = deleteCount { parts.append("删词 \(n)") }
            if cursor { parts.append("移动光标") }
            if let firstCandidate { parts.append("选 " + firstCandidate) }
            return parts.joined(separator: "、")
        }
    }

    /// 键现在和“没按下”时不一样的话，返回它的状态（浮起、按下、删词、移动光标），否则 nil。
    private func liveState(of key: Key) -> TileState? {
        // 弹出放大字母时，这个键照常显示按下的样子（字母块浮在它上方，不盖住它）；浮起见 liftedKey，弹出时不浮起。
        let st = TileState(lifted: key == liftedKey, pressed: key == highlightedKey,
                           deleteCount: deleteMode && key.action == .backspace ? deleteCount : nil,
                           cursor: cursorMode && key.action == .space,
                           firstCandidate: key.action == .space && !cursorMode ? spaceHint : nil)
        return st == TileState() ? nil : st
    }

    /// 各个变了样子的键的小图层（按键在 tilesView 里）。键 → (缓存键, 状态, 样子, 视图)。
    private var tiles: [String: (state: TileKey, tile: TileState, look: KeysLook, view: PaintView)] = [:]

    /// 按键小图层按“键、状态、样子、主题、字号、范围、缩放”缓存（大屏模式浮起的键带投影，现画一张离屏 2–3 ms、
    /// 真实窗口 3.7–5 ms）。再次浮起、按下同一个键时直接用；要用的几种（见 prewarmNext）在空闲时提前画好。
    private var tileCache = ImageCache<TileKey>()
    /// 按键小图、放大字母的缓存键。用结构体不用拼字符串：每提前画一张都要把所有键过一遍，拼字符串（反射）占过提前画图四成的时间
    /// （2026-12-24 取样）。
    private struct TileKey: Hashable {
        var label: String
        var x: CGFloat, y: CGFloat
        /// nil 是放大字母。
        var tile: TileState?
        var look: KeysLook
        var theme: String
        var fontScale: CGFloat
        /// 图的范围。
        var minX: CGFloat, minY: CGFloat, width: CGFloat, height: CGFloat
        var scale: CGFloat
    }
    private func imageKey(_ key: Key, _ st: TileState?, _ look: KeysLook, rect: CGRect, scale: CGFloat) -> TileKey {
        TileKey(label: key.label, x: key.frame.minX, y: key.frame.minY, tile: st, look: look, theme: theme.name, fontScale: fontScale,
                minX: rect.minX, minY: rect.minY, width: rect.width, height: rect.height, scale: scale)
    }

    /// 字节上限，按整块键盘一张图的大小算（530 × 340 pt、2 倍像素时一张 2.7 MB）：
    /// - 按键小图 2 倍：一种样子要用的全放得下（浮起的字很小；大头是功能键浮起时按下的整张图），再留一些给刚切换前的样子。
    /// - 放大字母 0.5 倍：只有字那一小块，一种样子全放得下。
    private var keyboardBytes: Int { PaintView.pixels(bounds.width, keysView.scale) * PaintView.pixels(bounds.height, keysView.scale) * 4 }
    private var tileBudget: Int { 2 * keyboardBytes }
    private var popupBudget: Int { keyboardBytes / 2 }

    private func tileID(_ key: Key) -> String { "\(key.label)|\(key.frame)" }
    /// 离屏画一张按键小图（和小图层 PaintView 现画的一样：图从范围左上角开始）。
    private func renderTile(_ key: Key, _ st: TileState, _ look: KeysLook, rect: CGRect, scale: CGFloat) -> CGImage? {
        guard let ctx = PaintView.makeBitmap(size: rect.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: rect.size), scale: scale) { _ in
            NSGraphicsContext.current?.cgContext.translateBy(x: -rect.minX, y: -rect.minY)
            self.drawKey(key, look: look, state: st, u: self.unit)
        }
        return ctx.makeImage()
    }

    /// 同步按键：底图的样子变了就换底图；按下等状态变了的键，更新各自的小图层。
    private func syncKeys() {
        let look = currentLook
        if look != drawnLook {
            // 切换语言只换地球键那块；底图中英文共用，不用换。
            if baseKey(look) != drawnLook.map(baseKey) { keysView.needsDisplay = true }
            if look.language != drawnLook?.language { globeLabelView.needsDisplay = true }
            if showsLockLabel(look) { lockLabelView.needsDisplay = true }
            lockLabelView.isHidden = !showsLockLabel(look)
            drawnLook = look
            prewarmGen += 1
            // 换了样子（如切换了语言），接下来可能用到的图也变了。
            scheduleKeysPrewarm()
            // 换了层（符号层、字母层），光标下的键也换了。
            if hoverKey != nil { hoverKey = hoverPoint.flatMap { hoverKeyAt($0) } }
        }
        var want: [String: (Key, TileState)] = [:]
        let keys = KeyboardLayout.keys(for: look.layer)
        for key in [liftedKey, highlightedKey, deleteMode ? keys.first { $0.action == .backspace } : nil,
                    (cursorMode || spaceHint != nil) ? keys.first { $0.action == .space } : nil].compactMap({ $0 }) {
            if let st = liveState(of: key) { want[tileID(key)] = (key, st) }
        }
        for (id, t) in tiles where want[id] == nil { t.view.removeFromSuperview(); tiles[id] = nil }
        let scale = keysView.scale
        for (id, (key, st)) in want {
            let rect = tileRect(for: key, st, look)
            let state = imageKey(key, st, look, rect: rect, scale: scale)
            guard tiles[id]?.state != state else { continue }
            let v = tiles[id]?.view ?? {
                let v = PaintView { [unowned self] r in
                    // 小图层自己的坐标从 0 开始，挪回键盘坐标再画。
                    // 按图层现在的位置挪（同一个键从浮起变回普通时，范围会变）。
                    guard let ctx = NSGraphicsContext.current?.cgContext, let t = self.tiles[id] else { return }
                    ctx.translateBy(x: -t.view.frame.minX, y: -t.view.frame.minY)
                    self.drawKey(key, look: t.look, state: t.tile, u: self.unit)
                }
                v.name = "按键 \(key.label)"
                v.cachedImage = { [unowned self] _ in self.tiles[id].flatMap { self.tileCache.get($0.state) } }
                v.didRender = { [unowned self] img in
                    guard let tile = self.tiles[id], tile.tile.firstCandidate == nil else { return }
                    let k = tile.state
                    self.tileCache.budget = self.tileBudget
                    self.tileCache.store(img, for: k, gen: self.prewarmGen)
                    self.onFreshRender?(self.tiles[id]?.tile.lifted == true ? "浮起的按键小图 \(key.label)" : "按键小图 \(key.label)")
                    self.scheduleKeysPrewarm()
                }
                self.tilesView.addSubview(v)
                return v
            }()
            v.frame = rect
            v.needsDisplay = true
            tiles[id] = (state, st, look, v)
        }
        updatePopup()
        // 浮起的键放大了，要盖在其他键的小图层上面；它的底子紧挨在它下面（按下时小图自带底子，见 tileRect）。
        if let k = liftedKey, let t = tiles[tileID(k)] {
            showBase(liftBaseView, shadowBase(.lift, in: liftRect(k), scale: scale), under: t.view)
            if !tilesView.subviews.suffix(2).elementsEqual([liftBaseView, t.view]) {
                for v in [liftBaseView, t.view] { tilesView.addSubview(v, positioned: .above, relativeTo: nil) }
            }
        } else {
            liftBaseView.isHidden = true
        }
    }

    /// 键的小图层范围，对齐到整像素（小图不被拉伸）：
    /// - 不浮起：键画大 1 pt（盖住底图上同一个键的抗锯齿边，不留一圈底色），再留 2 pt 余量和按下时描边的宽度。
    /// - 浮起：底子和投影在 liftBaseView，这里只有字周围的一小块（见 glyphRect）。
    /// - 浮起时按下：描边压在投影上，拆开叠会有舍入误差，所以还是一整张，范围和底子一样。
    private func tileRect(for key: Key, _ st: TileState, _ look: KeysLook) -> CGRect {
        let s = keysView.scale
        guard st.lifted else {
            let r = keyRect(key).insetBy(dx: -max(3, unit * 0.05), dy: -max(3, unit * 0.05))
            let px = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s).integral
            return CGRect(x: px.minX / s, y: px.minY / s, width: px.width / s, height: px.height / s)
        }
        let lr = liftRect(key)
        return glyphRect(labelBox(for: key, st, look, in: lr, u: unit * Self.liftScale * fontScale), on: shadowBase(.lift, in: lr, scale: s), in: lr)
    }

    /// 键上的字占多大一块（和 drawLabel 的字号、居中一致）。单个字符量墨迹；其他按字数和字号往大估；
    /// 拿不准的（删词等临时文字）返回 nil。
    private func labelBox(for key: Key, _ st: TileState, _ look: KeysLook, in r: CGRect, u: CGFloat) -> CGRect? {
        guard st == TileState(lifted: true) else { return nil }
        func centered(_ text: String, _ size: CGFloat, in r: CGRect) -> CGRect {
            let b = inkBox(text, size: size, weight: .semibold)
            return b.ink.offsetBy(dx: r.midX - b.size.width / 2, dy: r.midY - b.size.height / 2)
        }
        let count: Int
        switch key.action {
        case .globe:
            let g = globeLayout(in: r, u: u)
            return g.icon.insetBy(dx: -1, dy: -1).union(centered(look.language, u * 0.22, in: g.label))
        case .char(let c): return centered(look.shift != .off ? String(c).uppercased() : String(c), u * 0.48, in: r)
        case .shift: count = 1
        case .space: count = 5
        default: count = key.label.count
        }
        let em = u * (count > 1 ? 0.3 : 0.48)
        return CGRect(x: r.midX - em * 0.6 * CGFloat(count), y: r.midY - em * 0.6, width: em * 1.2 * CGFloat(count), height: em * 1.2)
    }

    /// 键上用的系统字体，留着不放：没人留时每次现取约 0.055 ms，头一次用它排版又要这么久，比把一个键的字画上去还慢
    /// （2026-12-24 离屏量）。
    private struct FontKey: Hashable { var size: CGFloat; var weight: CGFloat }
    private var fontCache: [FontKey: NSFont] = [:]
    private func keyFont(_ size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let k = FontKey(size: size, weight: weight.rawValue)
        if let f = fontCache[k] { return f }
        let f = NSFont.systemFont(ofSize: size, weight: weight)
        fontCache[k] = f
        return f
    }

    /// 一段字的排版大小（NSAttributedString.size）和墨迹范围（相对 draw(at:) 的点，已留出抗锯齿的余量），量一次存起来。
    private struct InkKey: Hashable { var text: String; var size: CGFloat; var weight: CGFloat }
    private var inkCache: [InkKey: (size: CGSize, ink: CGRect)] = [:]
    private func inkBox(_ text: String, size: CGFloat, weight: NSFont.Weight) -> (size: CGSize, ink: CGRect) {
        let k = InkKey(text: text, size: size, weight: weight.rawValue)
        if let v = inkCache[k] { return v }
        let font = keyFont(size, weight: weight), str = NSAttributedString(string: text, attributes: [.font: font])
        let b = CTLineGetBoundsWithOptions(CTLineCreateWithAttributedString(str), .useGlyphPathBounds), m = size * 0.03 + 1
        let v = (str.size(), CGRect(x: b.minX, y: font.ascender - b.maxY, width: b.width, height: b.height).insetBy(dx: -m, dy: -m))
        inkCache[k] = v
        return v
    }

    /// 浮起的键、放大字母上面那层的范围，b 是底子，r 是底子的圆角块，box 是字的范围：
    /// - 字全在底子不透明的部分里：只要字周围的一小块，对齐到整像素。
    /// - 不在（字号特大时个别键）或拿不准（nil）：和底子一样大，整张画，底子图层藏起来。
    /// 不透明的部分：让开 1 pt 细边、抗锯齿和底子对齐整像素的半个像素，四个角还要在圆角里面。
    /// 范围估小了、字被裁掉的话，测速会报（liftLayersMismatchForBench）。
    private func glyphRect(_ box: CGRect?, on b: ShadowBase, in r: CGRect) -> CGRect {
        guard let box else { return b.frame }
        let s = keysView.scale, edge = 1 + 1 / s, inner = r.insetBy(dx: edge, dy: edge), rad = unit * b.kind.radius - edge
        let x0 = (box.minX * s).rounded(.down) / s, x1 = (box.maxX * s).rounded(.up) / s
        let y0 = (box.minY * s).rounded(.down) / s, y1 = (box.maxY * s).rounded(.up) / s
        let left = min(x0 - inner.minX, inner.maxX - x1), top = min(y0 - inner.minY, inner.maxY - y1)
        // 最靠外的角到圆角圆心的距离不超过半径。
        guard left >= 0, top >= 0, hypot(max(0, rad - left), max(0, rad - top)) <= rad else { return b.frame }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    private func keyRect(_ key: Key) -> CGRect { toView(key.frame).insetBy(dx: unit * 0.06, dy: unit * 0.06) }
    /// 浮起的键：以键心放大 1.16 倍。
    private static let liftScale: CGFloat = 1.16
    private func liftRect(_ key: Key) -> CGRect {
        let r = keyRect(key)
        let w = r.width * Self.liftScale, h = r.height * Self.liftScale
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            guard newValue else { super.needsDisplay = false; return }
            if heldSystemBar != nil && (controller.language.kind != .pinyin || controller.usingDirectChinese ||
                controller.suppressOutput || deleteMode || cursorMode || notice != nil || dictationActive) {
                discardSystemBar()
            }
            syncChoicePanel()
            syncKeys()
            if heldSystemBar != nil { return }
            let top = topSignature
            if top != drawnTop { topView.needsDisplay = true; drawnTop = top }
        }
    }

    /// 顶层（拖动条、候选栏）画出来的内容取决于的所有状态，变了才重画顶层。
    /// 漏了哪一项，测速里的漏画检查（staleForBench）会报出来。
    /// 只记会画出来的：删词的词数和预览只在删词时画，选中哪个候选只在有候选时画，系统候选只在 showsSystem 时画
    /// （这样“候选清空后”的候选栏不管之前是什么状态，签名都一样，能提前画好，见 topCleared）。
    private var topSignature: String {
        let cands = barCandidates
        var parts: [String] = [notice ?? "", "\(dictationActive)", "\(String(describing: windowDrag)) \(hidePressed) \(hoverButton?.rawValue ?? "-")",
                               deleteMode ? "删词 \(deleteCount) \(deletePreview.map { "预览:" + $0 } ?? "未读到")" : "",
                               "\(barCanUndo) \(barCanRedo) \(showsSystem) \(cands.isEmpty ? "" : String(describing: controller.selectedCandidate))"]
        if showsSystem { parts += systemCandidates }
        if !topCleared, controller.usingDirectChinese {
            parts += ["direct", controller.chineseSpelling, String(controller.chinesePage), String(controller.chinesePages), String(controller.chinesePartial)]
        }
        for i in cands.indices { parts.append("\(cands[i])|\(controller.label(at: i))|\(controller.hint(at: i) ?? "")") }
        parts.append("\(showsChineseSuggestions) \(accessorySymbol) \(expanded ? choiceLayout.page : 0)")
        parts.append("推荐 " + barPredictions.joined(separator: " "))
        return parts.joined(separator: "\u{1}")
    }
    private var drawnTop: String?

    /// 顶层的图按签名缓存几张（加上主题、字号、尺寸、缩放）。切换语言时候选清空，清空后的候选栏在空闲时提前画好。
    private var topCache: [String: CGImage] = [:]
    private var topCacheOrder: [String] = []
    private static let topCacheLimit = 4
    /// 候选清空后的候选栏（提前画好的），单独存，不被上面的几张挤掉。
    private var clearedTop: (key: String, image: CGImage)?
    private func topCacheKey(scale: CGFloat) -> String {
        "\(topSignature)\u{2}\(theme.name)|\(fontScale)|\(topView.bounds.size)|\(scale)"
    }
    private func storeTop(_ img: CGImage, for k: String) {
        if topCache.updateValue(img, forKey: k) == nil { topCacheOrder.append(k) }
        if topCacheOrder.count > Self.topCacheLimit { topCache[topCacheOrder.removeFirst()] = nil }
    }

    /// 顶层不随候选变的部分（拖动条、隐藏和缩放按钮、撤销和麦克风按钮）先画在一张顶层大小的图上，按状态缓存。
    /// 候选变了重画顶层时把它整张铺上（逐像素复制），再在上面画文字，和整个现画的结果一模一样（先画的就是这几样），
    /// 省掉每次现画几个 SF Symbol 图标（2380 px 宽离屏测约占顶层重画的一半）。空闲时提前画好（prewarmTopBase）；
    /// 没有现成的就整个现画。最多存 2 张（530 × 340 pt、2 倍像素时每张约 0.7 MB），常用的是能撤销、不能撤销两种。
    private var topBaseCache: [String: CGImage] = [:]
    private var topBaseOrder: [String] = []
    private static let topBaseLimit = 2
    private func topBaseKey(scale: CGFloat) -> String {
        "\(String(describing: windowDrag)) \(hidePressed) \(hoverButton?.rawValue ?? "-") \(accessorySymbol) \(barCanUndo) \(barCanRedo)"
            + "|\(theme.name)|\(fontScale)|\(bounds.size)|\(topView.bounds.size)|\(scale)"
    }
    private func drawTopBase() {
        drawHandles(unit)
        drawMicButton()
        if !expanded { drawUndoButton() }
    }
    /// 现在的状态和候选清空后的状态（切换语言、点键后不能撤销）各画一张底。
    private func prewarmTopBase(scale: CGFloat) -> Bool {
        for cleared in [false, true] {
            topCleared = cleared
            defer { topCleared = false }
            let k = topBaseKey(scale: scale)
            guard topBaseCache[k] == nil else { continue }
            guard let ctx = PaintView.makeBitmap(size: topView.bounds.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return false }
            PaintView.draw(in: ctx, rect: topView.bounds, scale: scale) { _ in self.drawTopBase() }
            guard let img = ctx.makeImage() else { return false }
            topBaseCache[k] = img
            topBaseOrder.append(k)
            if topBaseOrder.count > Self.topBaseLimit { topBaseCache[topBaseOrder.removeFirst()] = nil }
            return true
        }
        return false
    }

    /// 为 true 时顶层按“候选清空后”（切换语言、点键之后）的状态画和算签名：没有候选、推荐、系统候选，不能撤销。
    /// 只在提前画图时临时打开。
    private var topCleared = false
    private var barCandidates: [String] { topCleared ? [] : controller.candidates }
    private var barPredictions: [String] { topCleared ? [] : controller.predictions }
    private var barCanUndo: Bool { !topCleared && controller.canUndoDelete }
    private var barCanRedo: Bool { !topCleared && controller.canRedoDelete }

    // 圆角背景由显卡合成，不在 draw 里填（整块填一遍 2380 px 宽时约 10 ms，2026-11-28 测）。
    // 截图（cacheDisplay）不带毛玻璃和图层属性，截图时才自己填一个不透明的近似色。
    private var drawsBackground = false

    /// 整块键盘的截图：缩放时的快照、--snapshot 用。background 为 false 时不填底色（按键是半透明的，
    /// 横幅自己在下面合成毛玻璃）。
    func snapshot(background: Bool = true) -> NSBitmapImageRep? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        drawsBackground = background
        // 不要底色时，窗口自己的毛玻璃层和底色层也藏起来（截图时它们会画成一整块不透明的灰）。
        let layers = [glass, tintView]
        let hidden = layers.map(\.isHidden)
        if !background { layers.forEach { $0.isHidden = true } }
        defer {
            drawsBackground = false
            zip(layers, hidden).forEach { $0.isHidden = $1 }
        }
        cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// 窗口和按键的圆角（键宽为单位），照方案 B。
    static let windowRadiusUnits: CGFloat = 0.4
    static let keyRadiusUnits: CGFloat = 0.2
    /// 角上按钮的小方块离顶边、侧边的距离和边长（键宽为单位）：中心 0.08 + 0.39 / 2 = 0.275，和拖动条中线一样。
    static let cornerInsetUnits: CGFloat = 0.08
    static let cornerBoxUnits: CGFloat = 0.39
    private func cornerBox(right: Bool) -> CGRect {
        let e = Self.cornerInsetUnits * unit, s = Self.cornerBoxUnits * unit
        return CGRect(x: right ? bounds.width - e - s : e, y: e, width: s, height: s)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        if bounds.size != oldSize { releaseCaches() }
        layoutLayers()
    }

    /// 上次排版（layoutLayers）时窗口的像素倍数和色彩空间。
    private var laidOutBacking: (scale: CGFloat, colorSpace: NSColorSpace?)?

    /// 窗口换到像素倍数或色彩空间不同的屏幕（如从 2 倍屏拖到 1 倍屏）：各层范围是按旧倍数对齐到整像素的，
    /// 缓存的图也是按旧倍数、旧色彩空间画的，全部重新排版、作废。不然弹出图层（updatePopup 只看键、样子、主题、字号）
    /// 还用旧范围，取到的新倍数的图差一个像素；按键小图层的缓存键还是旧倍数的，会拿旧倍数的大图。
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let old = laidOutBacking, old.scale != keysView.scale || old.colorSpace != window?.colorSpace else { return }
        releaseCaches()
        layoutLayers()
    }

    /// 按现在的尺寸和像素倍数摆好各层，整块重画。
    private func layoutLayers() {
        laidOutBacking = (keysView.scale, window?.colorSpace)
        let radius = unit * Self.windowRadiusUnits
        glass.frame = bounds
        glass.maskImage = Self.roundedMask(radius: radius)
        tintView.frame = bounds
        tintView.layer?.cornerRadius = radius
        tintView.layer?.borderWidth = theme.panelBorderWidth
        // 顶层只有顶部那一条，高度对齐到整像素（图不被拉伸）。
        let s = keysView.scale
        topView.frame = CGRect(x: 0, y: 0, width: bounds.width,
                               height: ((keysOrigin.y - unit * KeyboardLayout.numberRowHeight) * s).rounded(.up) / s)
        keysView.frame = keysFrame
        globeLabelView.frame = globeHole.offsetBy(dx: -keysView.frame.minX, dy: -keysView.frame.minY)
        globeLabelView.isHidden = !usesGlobeHole
        lockLabelView.frame = lockRect.offsetBy(dx: -keysView.frame.minX, dy: -keysView.frame.minY)
        tilesView.frame = bounds
        choiceView.frame = bounds
        trailView.frame = bounds
        trailView.headWidth = trailWidth
        for (_, t) in tiles { t.view.removeFromSuperview() }
        tiles = [:]
        // 气泡的范围也按像素倍数对齐（setBubble 重新算）。
        if bubbleText != nil { setBubble(bubbleText) }
        redrawAll()
    }

    /// 按键底图层的范围：从数字行往上 4 pt 开始（键的投影最多伸出键 3 pt）到底边。上面是顶栏，没有按键，
    /// 不放进这层：每张底图少约四分之一的内存，整块重画也少清一块（530 × 340 pt 时一张 2.9 → 2.2 MB）。
    /// 顶边取整数 pt：不管在几倍像素的屏幕上都落在整像素上（第一次排版时可能还不在窗口里，不知道是几倍）。
    /// 高度不是整数 pt 时（只有截图 --snapshot：键盘高度按宽度算、不取整；窗口和测速的高度都是整数）不裁：
    /// 那时 AppKit 截图给挪开的子视图另算设备坐标，个别字形量化到相邻的像素，截图和以前差几个像素（2026-11-29 实测）。
    /// 截图不用缓存，不裁不费内存。测速（--bench-draw）检查裁过的图和不裁的整张图逐字节相同（keysTrimMismatchForBench）。
    private var keysFrame: CGRect {
        guard bounds.height == bounds.height.rounded() else { return bounds }
        let top = max(0, (keysOrigin.y - unit * KeyboardLayout.numberRowHeight - Self.keyShadowMargin - 1).rounded(.down))
        return CGRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)
    }

    /// 整块重画：三层全部。
    private func redrawAll() {
        syncChoicePanel()
        drawnLook = nil
        drawnTop = nil
        topView.needsDisplay = true
        if bubbleText != nil { bubbleView.needsDisplay = true }
        shownPopup = nil
        for v in [liftBaseView, popupBaseView] { v.imageID = nil }
        syncKeys()
    }

    /// 轨迹圆头的直径（彗星尾最粗处，照 iOS 录屏估的）。
    private var trailWidth: CGFloat { unit * 0.38 }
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

    /// 左上角隐藏按钮（和右上角缩放手柄对称）：点一下收起键盘，和 ⌃⌥Space 一样。
    private var hideButton: CGRect {
        CGRect(x: 0, y: 0, width: unit * 0.9, height: candidateTop + unit * 0.1)
    }
    /// 顶部和候选栏两端的小按钮：指针停在上面时画一块浅色圆角底（悬浮效果）。
    private enum TopButton: String { case hide, grip, undo, mic }
    private var hoverButton: TopButton? {
        didSet { if hoverButton != oldValue { needsDisplay = true } }
    }
    private func topButton(at p: CGPoint) -> TopButton? {
        if hideButton.contains(p) { return .hide }
        if resizeGrip.contains(p) { return .grip }
        let slack = { (r: CGRect) in r.insetBy(dx: -self.unit * 0.08, dy: -self.unit * 0.12) }
        if slack(undoRect).contains(p) { return controller.canUndoDelete || controller.canRedoDelete ? .undo : nil }
        if slack(micRect).contains(p) { return .mic }
        return nil
    }
    /// 截图用：按住某个键不松开（看按下、弹出放大字母的样子）。
    func pressForSnapshot(_ label: String) {
        guard let key = KeyboardLayout.keys(for: controller.layer).first(where: { $0.label == label }) else { return }
        let r = keyRect(key)
        begin(at: CGPoint(x: r.midX, y: r.midY))
    }

    /// 截图用：轨迹按滑动中（还没松手）的样子画。
    func showLiveTrailForSnapshot() { trailView.showLiveForSnapshot() }
    /// 截图用：轨迹改用一个假时钟，每次画得一样。之后 simulateSwipe 按真人的速度（每秒约 9 个键宽）
    /// 让假时钟往前走，截图里只剩最后约 0.28 秒那一截彗星，和真实滑动时看到的一样。
    func freezeTrailClockForSnapshot() {
        snapshotTrailTime = 1000
        trailView.clock = { [unowned self] in self.snapshotTrailTime ?? 0 }
    }
    private var snapshotTrailTime: CFTimeInterval?
    /// 截图里模拟滑动的速度（键宽 / 秒）。
    private static let snapshotSwipeSpeed: CGFloat = 9
    /// 检查用：轨迹视图。
    var trailViewForCheck: TrailView { trailView }
    /// 截图用：当作指针停在某个按钮上（hide、grip、undo、mic）。
    func setHoverForSnapshot(_ name: String) { hoverButton = TopButton(rawValue: name) }
    /// 截图用：大屏模式下让这个键浮起（光标停在上面的样子）。
    func liftForSnapshot(_ label: String) {
        // 先按现在的样子同步一次：样子变了（如 SNAP_SHIFT）时 syncKeys 会按指针位置重算光标下的键，盖掉这里设的。
        syncKeys()
        hoverKey = KeyboardLayout.keys(for: controller.layer).first(where: { $0.label == label })
        syncKeys()
    }
    /// 角上两个按钮的悬停效果：不画底色，只把图标调亮（2026-11-28 用户定：角上的底色和窗口圆角对不齐）。
    /// 深色主题是纯白，浅色主题是纯黑（按键文字色去掉透明度）。
    private var hoverIcon: NSColor { theme.keyText.withAlphaComponent(1) }
    /// 候选栏两端按钮（撤销、麦克风）的悬停底色：深色主题是浅白，浅色主题是浅灰。
    private var hoverFill: NSColor { theme.keyText.withAlphaComponent(0.14) }
    /// 以 c 为中心画悬停底（size 是边长）。
    private func drawHover(_ b: TopButton, center c: CGPoint, size: CGFloat) {
        guard hoverButton == b else { return }
        hoverFill.setFill()
        let r = CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size)
        NSBezierPath(roundedRect: r, xRadius: size * 0.28, yRadius: size * 0.28).fill()
    }

    /// 正按着隐藏按钮（松手时还在按钮上才收起，移开再松手就取消）。
    private var hidePressed = false
    var onHide: (() -> Void)?

    private enum WindowDrag { case move, resize }
    /// 开始、结束拖动窗口都算一次操作：空闲预画从结束拖动时重新计时（见 scheduleKeysPrewarm）。
    private var windowDrag: WindowDrag? { didSet { lastInput = prewarmClock.now() } }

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

    /// 主候选行（大字）和次候选行（小字）。左右各让出语音输入按钮的宽度：候选、提示都居中在整个键盘上
    /// （只让右边的话会偏左半个按钮），也不压到按钮。
    private var mainRow: CGRect {
        CGRect(x: pad + Self.micUnits * unit, y: candidateTop, width: bounds.width - 2 * (pad + Self.micUnits * unit),
               height: Self.mainCandidateUnits * unit)
    }
    private var subRow: CGRect {
        CGRect(x: mainRow.minX, y: mainRow.maxY, width: mainRow.width, height: Self.subCandidateUnits * unit)
    }
    /// 候选栏里居中显示的一句提示（删除预览、出错提示）。
    private var messageRow: CGRect { mainRow }
    /// 候选栏右端的语音输入按钮（占的宽度，键宽为单位）和它的范围。
    static let micUnits: CGFloat = 1.0
    var micRect: CGRect {
        let w = unit * 0.8, h = unit * 0.64
        let mid = mainRow.midY
        return CGRect(x: bounds.width - pad - unit * 0.06 - w, y: mid - h / 2, width: w, height: h)
    }

    /// 候选栏左端的撤销按钮（和右端的语音输入按钮对称）：滑动删词后可以点，变亮（和麦克风同色）；撤销后变成重做（再删一次），
    /// 重做后又变回撤销；平时是暗的。
    var undoRect: CGRect {
        let m = micRect
        return CGRect(x: bounds.width - m.maxX, y: m.minY, width: m.width, height: m.height)
    }
    private func drawUndoButton() {
        let r = undoRect
        let redo = barCanRedo
        let color = barCanUndo || redo ? theme.candidateText : theme.candidateText.withAlphaComponent(0.28)
        drawHover(.undo, center: CGPoint(x: r.midX, y: r.midY), size: min(r.width, r.height))
        if let sym = symbol(redo ? "arrow.uturn.forward" : "arrow.uturn.backward", size: unit * 0.28 * fontScale, weight: .medium, color: color) {
            let s = sym.size
            sym.draw(in: CGRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }

    /// 点了撤销按钮：能重做就重做，否则撤销（都不能时什么都不做）。探针也用它。
    func pressUndoButton() {
        if controller.canRedoDelete { controller.redoDelete() } else { controller.undoDelete() }
    }

    /// 有中文候选时改为展开或收起，听写中的停止按钮始终优先。
    private func drawMicButton() {
        let r = micRect
        if dictationActive {
            NSColor.systemRed.setFill()
            let d = min(r.width, r.height)
            NSBezierPath(ovalIn: CGRect(x: r.midX - d / 2, y: r.midY - d / 2, width: d, height: d)).fill()
        } else {
            drawHover(.mic, center: CGPoint(x: r.midX, y: r.midY), size: min(r.width, r.height))
        }
        let color = dictationActive ? NSColor.white : theme.candidateText
        if let sym = symbol(accessorySymbol, size: unit * 0.3 * fontScale, weight: .regular, color: color) {
            let s = sym.size
            sym.draw(in: CGRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }
    private func slot(_ i: Int, in row: CGRect) -> CGRect {
        CGRect(x: row.minX + CGFloat(i) * row.width / 3, y: row.minY, width: row.width / 3, height: row.height)
    }

    /// 点了候选栏右端的语音输入按钮（App 去触发听写工具）。
    var onDictation: (() -> Void)?
    /// 正在听写：语音输入按钮显示成红色。
    var dictationActive = false { didSet { if dictationActive != oldValue { expansion = nil; candidatesChanged = true; needsDisplay = true } } }
    /// 候选栏里短暂显示的提示（如“Handy 没在运行”），App 设置并负责清掉。
    var notice: String? { didSet { if notice != nil { expansion = nil }; needsDisplay = true } }

    // 等待系统拼音期间只留顶栏位图。辅助功能按钮和命中范围立即作废，
    // 不让下排拼音、空栏和麦克风轮流占据主行。键帽和轨迹仍然实时更新。
    private var heldSystemBar: CGImage?
    private var barTimeout: DispatchWorkItem?

    func holdSystemBar() {
        guard controller.language.kind == .pinyin, !controller.usingDirectChinese,
              !controller.suppressOutput, !dictationActive, notice == nil, !controller.directBlocked(),
              pressedKey == nil || pressedKey?.isLetter == true ||
                  ((pressedKey?.action == .backspace || pressedKey?.action == .space) &&
                   (showsSystem || heldSystemBar != nil)) else {
            finishSystemBarUpdate()
            return
        }
        if heldSystemBar == nil {
            if !choiceView.isHidden {
                // 从整面板选字时，先画一行收起的候选，不保留面板标题。
                heldSystemBar = topView.render(scale: topView.scale)
                topView.needsDisplay = true
            } else if let contents = topView.layer?.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
                heldSystemBar = (contents as! CGImage)
            }
        }
        guard heldSystemBar != nil else { return }
        systemRects = []
        // 选字在松手时触发，直接用等待回包的时限。滑动要给手势本身留时间。
        armBarTimeout(pressedKey == nil || pressedKey?.action == .space ? 0.6 : 1.5)
    }

    private func armBarTimeout(_ delay: Double) {
        barTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.finishSystemBarUpdate() }
        barTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: timeout)
    }

    private func discardSystemBar() {
        guard heldSystemBar != nil else { return }
        barTimeout?.cancel()
        barTimeout = nil
        heldSystemBar = nil
        drawnTop = nil
        candidatesChanged = true
    }

    func finishSystemBarUpdate() {
        guard heldSystemBar != nil else { return }
        discardSystemBar()
        needsDisplay = true
    }

    /// 系统输入法的候选（中文模式，由 App 读入）。非空时主候选行显示它们，我们的拼音候选挪到次候选行。
    var systemCandidates: [String] = [] {
        didSet {
            if oldValue != systemCandidates { candidatesChanged = true; expansion = nil }
            needsDisplay = true
        }
    }
    private var candidatesChanged = false
    private var pressedChineseRevision = 0
    /// 远看提示只改变键帽，点按仍确认当前首选。
    var spaceHint: String? {
        guard bigScreen.enabled && bigScreen.spaceHint else { return nil }
        return controller.usingDirectChinese ? controller.candidates.first : spaceCandidate
    }
    private var spaceCandidate: String? {
        guard showsSystem, let first = systemCandidates.first, !first.isEmpty else { return nil }
        return first
    }
    /// 新一笔开始时就撤掉上一轮候选，不等后台识别结束。
    var onStartInput: (() -> Void)?
    /// 点了第 i 个系统候选。
    var onPickSystem: ((Int) -> Void)?
    /// 每次点击、滑动、点候选之后调用（App 用它刷新系统候选）。
    var afterInput: (() -> Void)?
    /// 滑动删词时选区变了（App 用它去读选中的文字）。
    var onDeleteSelectionChange: (() -> Void)?
    /// 滑动删词结束（松手或收起）时问 App：焦点还在开始滑动时的那个 App 吗？不在就不删、不取消选区。
    /// App 同时清掉记下的目标、作废迟到的预览（见 DeleteTarget.finish）。
    var finishDeleteTarget: (() -> Bool)?
    /// 滑动删词时要删掉的文字（从目标文本框读到的选区），显示在候选栏。
    var deletePreview: String? { didSet { needsDisplay = true } }
    /// 最近一次绘制时各系统候选的位置，用于点击判断。
    private var systemRects: [CGRect] = []

    private var showsSystem: Bool { !topCleared && !controller.usingDirectChinese && controller.language.kind == .pinyin && !systemCandidates.isEmpty }

    // MARK: - 绘制

    /// 调试（--probe-drag）：各层 draw 被调用的次数。
    static var drawCount = 0
    /// 累计画图耗时（秒），帧率探针用来区分卡顿是不是画图造成的。
    static var drawSeconds: CFTimeInterval = 0
    /// 其中顶层（拖动条、候选栏）的部分。
    /// 横幅合成毛玻璃用：主题的底色、描边和圆角（键宽为单位）。
    var glassStyle: (tint: NSColor, border: NSColor, borderWidth: CGFloat, radiusUnits: CGFloat) {
        (theme.panelTint, theme.panelBorder, theme.panelBorderWidth, Self.windowRadiusUnits)
    }

    static var topDrawSeconds: CFTimeInterval = 0
    /// 累计处理鼠标事件的耗时（秒，不含画图），帧率探针用。
    static var handlerSeconds: CFTimeInterval = 0

    /// 本视图自己什么都不画（背景是图层属性，内容在三层子视图里），只在截图时填背景。
    /// 平时走 updateLayer（什么都不做）：只重写 draw 的话，AppKit 给本视图的图层配一张整块键盘大小的位图，里面什么都没有
    /// （530 × 340 pt、2 倍像素时约 2.9 MB，2026-11-29 测）。截图填背景时照旧走 draw（走 updateLayer 时截图的圆角外沿
    /// 抗锯齿差几个像素）。
    override var wantsUpdateLayer: Bool { !drawsBackground }
    override func updateLayer() {}
    override func draw(_ dirtyRect: NSRect) {
        guard drawsBackground else { return }
        theme.snapshotFill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: unit * Self.windowRadiusUnits, yRadius: unit * Self.windowRadiusUnits).fill()
    }

    /// 画和 dirtyRect 相交的键。live 为 false 时画“没按下”的样子（底图）；为 true 时按现在的状态画（测速比较用）：
    /// 先画全部底图的样子，再在上面画变了样子的键，和窗口里“底图 + 小图层”的叠法一样。
    private func drawKeys(in dirtyRect: NSRect, look: KeysLook, live: Bool) {
        let keys = KeyboardLayout.keys(for: look.layer).filter { keyRect($0).insetBy(dx: -3, dy: -3).intersects(dirtyRect) }
        for key in keys { drawKey(key, look: look, state: nil, u: unit) }
        if live { drawKeyTiles(in: dirtyRect, look: look) }
    }

    /// 按现在的状态画变了样子的键（按键小图层的内容），浮起的键最后画（在最上面）。测速比较用。
    private func drawKeyTiles(in dirtyRect: NSRect, look: KeysLook) {
        let keys = KeyboardLayout.keys(for: look.layer).filter { keyRect($0).insetBy(dx: -3, dy: -3).intersects(dirtyRect) }
        for key in keys where key != liftedKey { if let st = liveState(of: key) { drawKey(key, look: look, state: st, u: unit) } }
        if let k = liftedKey, keys.contains(k), let st = liveState(of: k) { drawKey(k, look: look, state: st, u: unit) }
    }

    /// 画一个键。state 为 nil 时画“没按下”的样子；不为 nil 时只画叠在它上面的部分（按键小图层的内容）：
    /// - 删词、移动光标：要换文字，用不透明的底色整键盖住（画大 1 pt，盖住底图上这个键的边）。
    /// - 按下：键是半透明的，整键重画会和底图叠两层，所以只叠一层提亮再描一圈边（方案 A 的悬停效果）。
    private func drawKey(_ key: Key, look: KeysLook, state: TileState?, u: CGFloat) {
        let t = theme
        let r = keyRect(key)
        let radius = u * Self.keyRadiusUnits
        if let state {
            let cursor = state.cursor
            let deleting = state.deleteCount != nil
            let pressed = state.pressed
            if state.lifted {
                // 浮起（tvOS 焦点效果）：放大、不透明、带投影；底子和投影按尺寸缓存，免去每次现算 40px 级高斯模糊。
                let lr = liftRect(key)
                drawShadowBase(.lift, in: lr)
                drawLabel(for: key, in: lr, u: u * Self.liftScale * fontScale, look: look, tile: state, color: t.liftText, weight: .semibold)
                if pressed { drawRing(around: lr, radius: u * ShadowBase.Kind.lift.radius, u: u, color: t.pressedRing) }
                return
            }
            if cursor || deleting || state.firstCandidate != nil {
                let fill: NSColor = !deleting ? .controlAccentColor : ((state.deleteCount ?? 0) > 0 ? .systemRed : NSColor(white: 0.45, alpha: 1))
                fill.setFill()
                let big = r.insetBy(dx: -1, dy: -1)
                NSBezierPath(roundedRect: big, xRadius: radius + 1, yRadius: radius + 1).fill()
                drawLabel(for: key, in: r, u: u * fontScale, look: look, tile: state, color: .white)
                if pressed, state.firstCandidate != nil { drawRing(around: r, radius: radius, u: u, color: t.pressedRing) }
                return
            }
            if let solid = t.pressedSolid {
                // 键是不透明的（高对比）：整键换颜色。
                solid.fill.setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: -1, dy: -1), xRadius: radius + 1, yRadius: radius + 1).fill()
                drawLabel(for: key, in: r, u: u * fontScale, look: look, tile: nil, color: solid.text)
                return
            }
            t.pressedOverlay.setFill()
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            drawRing(around: r, radius: radius, u: u, color: t.pressedRing)
            return
        }
        let shiftOn = key.action == .shift && look.shift != .off
        let isSpecial = !(key.isLetter || key.action == .space)
        let fill = shiftOn ? t.shiftOnFill : (isSpecial ? t.fnFill : t.keyFill)
        drawKeyBase(in: r, radius: radius, fill: fill, border: isSpecial ? t.fnBorder : t.keyBorder, u: u)
        drawLabel(for: key, in: r, u: u * fontScale, look: look, tile: nil,
                  color: shiftOn ? t.shiftOnText : (isSpecial ? (t.fnText ?? t.keyText) : t.keyText))
    }

    /// 键的底子（投影、底色、外框、顶部亮边）按尺寸和颜色画一次存成小图，之后每个键只贴图：
    /// 每个键都现画这几层，整块重画要 15–22 ms（2026-11-29 测），贴图约 6 ms。
    private var keyBaseCache: [String: CGImage] = [:]

    /// 浮起的键、放大字母的底子：不透明的圆角块加投影。同尺寸的键共用一张图。
    private struct ShadowBase {
        enum Kind {
            case lift, popup
            /// 都以键宽为单位：圆角半径；投影的模糊半径、向下偏移、不透明度；画布四周、底下多留的余量。
            var radius: CGFloat { self == .lift ? 0.2 : 0.3 }
            var blur: CGFloat { self == .lift ? 0.32 : 0.3 }
            var drop: CGFloat { self == .lift ? 0.16 : 0.08 }
            var alpha: CGFloat { self == .lift ? 0.75 : 0.45 }
            var margin: CGFloat { self == .lift ? 0.45 : 0.32 }
            var extra: CGFloat { self == .lift ? 0.16 : 0.1 }
        }
        struct ID: Hashable { let kind: Kind; let width, height, u: Int; let scale: CGFloat; let theme: String }
        var kind: Kind { id.kind }
        let id: ID
        /// 画布大小（pt）和圆角块在里面的位置。
        let canvas: CGSize
        let block: CGRect
        /// 画布里有内容的部分（像素，原点在左上角），只留这块。投影的模糊随画布大小变，所以画完再裁，不改画布。
        let crop: CGRect
        /// 裁过的图放在哪（和传进来的 r 同一个坐标系，在整像素上）。
        let frame: CGRect
    }
    private var shadowBaseCache: [ShadowBase.ID: CGImage] = [:]

    /// 圆角块在 r 时的底子。
    private func shadowBase(_ kind: ShadowBase.Kind, in r: CGRect, scale: CGFloat) -> ShadowBase {
        let u = unit, m = (u * kind.margin).rounded(.up)
        let canvas = CGSize(width: r.width + 2 * m, height: r.height + 2 * m + (u * kind.extra).rounded(.up))
        let block = CGRect(x: m, y: m, width: r.width, height: r.height)
        // 投影最多伸出模糊半径再加不到 2 像素（测速 liftLayersMismatchForBench 检查裁掉的都是全透明）。
        let reach = u * kind.blur + 2 / scale
        let ink = block.insetBy(dx: -reach, dy: -reach).offsetBy(dx: 0, dy: u * kind.drop)
        let crop = CGRect(x: ink.minX * scale, y: ink.minY * scale, width: ink.width * scale, height: ink.height * scale).integral
            .intersection(CGRect(x: 0, y: 0, width: PaintView.pixels(canvas.width, scale), height: PaintView.pixels(canvas.height, scale)))
        let frame = CGRect(x: (((r.minX - m) * scale).rounded() + crop.minX) / scale, y: (((r.minY - m) * scale).rounded() + crop.minY) / scale,
                           width: crop.width / scale, height: crop.height / scale)
        let id = ShadowBase.ID(kind: kind, width: Int(r.width * 100), height: Int(r.height * 100), u: Int(u * 100), scale: scale, theme: theme.name)
        return ShadowBase(id: id, canvas: canvas, block: block, crop: crop, frame: frame)
    }

    /// 现画底子（没裁的整张画布）。
    private func paintShadowBase(_ b: ShadowBase, scale: CGFloat, colorSpace: CGColorSpace?) -> CGContext? {
        guard let ctx = PaintView.makeBitmap(size: b.canvas, scale: scale, colorSpace: colorSpace) else { return nil }
        let u = unit, t = theme, radius = u * b.kind.radius
        PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: b.canvas), scale: scale) { _ in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setShadow(offset: CGSize(width: 0, height: -u * b.kind.drop * scale), blur: u * b.kind.blur * scale,
                                                           color: NSColor(white: 0, alpha: b.kind.alpha).cgColor)
            (b.kind == .lift ? t.liftFill : t.popupFill).setFill()
            NSBezierPath(roundedRect: b.block, xRadius: radius, yRadius: radius).fill()
            NSGraphicsContext.restoreGraphicsState()
            if b.kind == .popup, let border = t.popupBorder {
                let p = NSBezierPath(roundedRect: b.block.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
                p.lineWidth = 1
                border.setStroke()
                p.stroke()
            }
        }
        return ctx
    }

    /// 在现在的画布上铺底子（r 是圆角块的位置）。没有缓存时现画一张存起来。
    private func drawShadowBase(_ kind: ShadowBase.Kind, in r: CGRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = ctx.ctm.a.magnitude
        let b = shadowBase(kind, in: r, scale: scale)
        if shadowBaseCache[b.id] == nil {
            shadowBaseCache[b.id] = paintShadowBase(b, scale: scale, colorSpace: ctx.colorSpace).flatMap { PaintView.crop($0, to: b.crop) }
        }
        guard let img = shadowBaseCache[b.id] else { return }
        ctx.saveGState()
        ctx.translateBy(x: b.frame.minX, y: b.frame.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(origin: .zero, size: b.frame.size))
        ctx.restoreGState()
    }

    /// 底子图层：浮起的键、放大字母各一个。
    private func makeBaseView(_ name: String, _ block: @escaping () -> (ShadowBase.Kind, CGRect)?) -> PaintView {
        let v = PaintView { _ in }
        v.name = name
        v.paint = { [unowned self, unowned v] _ in
            guard let (kind, r) = block() else { return }
            NSGraphicsContext.current?.cgContext.translateBy(x: -v.frame.minX, y: -v.frame.minY)
            self.drawShadowBase(kind, in: r)
        }
        v.cachedImage = { [unowned self] scale in block().flatMap { self.shadowBaseCache[self.shadowBase($0, in: $1, scale: scale).id] } }
        v.didRender = { [unowned self] _ in
            guard block() != nil else { return }
            self.onFreshRender?(name)
            self.scheduleKeysPrewarm()
        }
        return v
    }
    private lazy var liftBaseView = makeBaseView("浮起的键的底子") { [unowned self] in self.liftedKey.map { (.lift, self.liftRect($0)) } }
    private lazy var popupBaseView = makeBaseView("放大字母的底子") { [unowned self] in self.popupKey.map { (.popup, self.popupHead(for: $0)) } }
    /// 把底子图层摆到 b 的位置，换了图才重画。上面那层 top 和底子一样大时自带底子（见 glyphRect），底子图层藏起来。
    private func showBase(_ v: PaintView, _ b: ShadowBase, under top: PaintView) {
        v.isHidden = top.frame == b.frame
        guard !v.isHidden else { return }
        if v.frame != b.frame { v.frame = b.frame }
        if v.imageID != AnyHashable(b.id) { v.imageID = b.id; v.needsDisplay = true }
    }

    /// 键的投影最多伸出键几 pt（画键底子时剪在这个范围里）。
    static let keyShadowMargin: CGFloat = 3

    private func drawKeyBase(in r: CGRect, radius: CGFloat, fill: NSColor, border: NSColor?, u: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let scale = ctx.ctm.a.magnitude
        let m = Self.keyShadowMargin
        let size = CGSize(width: r.width + 2 * m, height: r.height + 2 * m)
        let id = "\(Int(r.width * 100))x\(Int(r.height * 100))|\(radius)|\(fill)|\(String(describing: border))|\(scale)|\(theme.name)"
        let img: CGImage
        if let c = keyBaseCache[id] {
            img = c
        } else {
            guard let bctx = PaintView.makeBitmap(size: size, scale: scale, colorSpace: ctx.colorSpace) else { return }
            PaintView.draw(in: bctx, rect: CGRect(origin: .zero, size: size), scale: scale) { _ in
                self.paintKeyBase(in: CGRect(x: m, y: m, width: r.width, height: r.height), radius: radius, fill: fill, border: border, u: u)
            }
            guard let made = bctx.makeImage() else { return }
            keyBaseCache[id] = made
            img = made
        }
        // 对齐到整像素再贴（不对齐时系统要逐像素重采样，整块重画慢一倍多）。当前画布是上下翻转的，贴图前翻回来。
        let d = r.insetBy(dx: -m, dy: -m)
        let dst = CGRect(x: (d.minX * scale).rounded() / scale, y: (d.minY * scale).rounded() / scale,
                         width: CGFloat(img.width) / scale, height: CGFloat(img.height) / scale)
        ctx.saveGState()
        ctx.translateBy(x: dst.minX, y: dst.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(origin: .zero, size: dst.size))
        ctx.restoreGState()
    }

    private func paintKeyBase(in r: CGRect, radius: CGFloat, fill: NSColor, border: NSColor?, u: CGFloat) {
        let t = theme
        let path = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        if let ctx = NSGraphicsContext.current?.cgContext {
            // 投影只画在键外面（键是半透明的，不能让投影透出来）：剪掉键本身，画往下错开的深色圆角。
            ctx.saveGState()
            let outside = CGMutablePath()
            outside.addRect(r.insetBy(dx: -Self.keyShadowMargin, dy: -Self.keyShadowMargin))
            outside.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.addPath(outside)
            ctx.clip(using: .evenOdd)
            let s = ctx.ctm.a.magnitude
            ctx.setShadow(offset: CGSize(width: 0, height: -t.keyShadow.dy * s), blur: t.keyShadow.blur * s, color: t.keyShadow.color.cgColor)
            NSColor.black.setFill()
            path.fill()
            ctx.restoreGState()
        }
        fill.setFill()
        path.fill()
        if let border {
            // 内描边（高对比）。
            let w = u * 0.025
            let b = NSBezierPath(roundedRect: r.insetBy(dx: w / 2, dy: w / 2), xRadius: radius - w / 2, yRadius: radius - w / 2)
            b.lineWidth = w
            border.setStroke()
            b.stroke()
        }
        if let outline = t.keyOutline {
            outline.setStroke()
            let o = NSBezierPath(roundedRect: r.insetBy(dx: -0.25, dy: -0.25), xRadius: radius, yRadius: radius)
            o.lineWidth = 0.5
            o.stroke()
        }
        if let hi = t.keyTopHighlight {
            // 键顶部内侧一道细亮边：键的形状减去往下挪 0.5 pt 的同一个形状。
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let edge = NSBezierPath()
            edge.append(path)
            edge.append(NSBezierPath(roundedRect: r.offsetBy(dx: 0, dy: 0.5), xRadius: radius, yRadius: radius))
            edge.windingRule = .evenOdd
            hi.setFill()
            edge.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawRing(around r: CGRect, radius: CGFloat, u: CGFloat, color: NSColor) {
        let w = max(1.5, u * 0.035)
        let ring = NSBezierPath(roundedRect: r.insetBy(dx: -w / 2, dy: -w / 2), xRadius: radius + w / 2, yRadius: radius + w / 2)
        ring.lineWidth = w
        color.setStroke()
        ring.stroke()
    }

    // MARK: - 点键时弹出的放大字母（大屏模式）

    /// 现在要弹出放大字母的键：按着的字符键（字母、数字、标点），开始滑动后不弹。
    private var popupKey: Key? {
        guard bigScreen.popupOn, let k = highlightedKey, case .char = k.action else { return nil }
        return k
    }
    private var shownPopup: String?
    private lazy var popupView: PaintView = {
        let v = PaintView { [unowned self] _ in
            guard let k = self.popupKey, let ctx = NSGraphicsContext.current?.cgContext else { return }
            let f = self.popupView.frame
            ctx.translateBy(x: -f.minX, y: -f.minY)
            self.drawPopup(for: k, look: self.currentLook)
        }
        v.name = "放大字母"
        // 放大字母按“键、样子、主题、字号、缩放”缓存，空闲时提前画好当前样子的字符键（prewarmPopups）。
        v.cachedImage = { [unowned self] scale in
            guard let k = self.popupKey else { return nil }
            return self.popupCache.get(self.imageKey(k, nil, self.currentLook, rect: self.popupView.frame, scale: scale))
        }
        v.didRender = { [unowned self] img in
            guard let k = self.popupKey else { return }
            self.popupCache.budget = self.popupBudget
            self.popupCache.store(img, for: self.imageKey(k, nil, self.currentLook, rect: self.popupView.frame, scale: self.popupView.scale), gen: self.prewarmGen)
            self.onFreshRender?("放大字母 \(k.label)")
            self.scheduleKeysPrewarm()
        }
        return v
    }()
    private var popupCache = ImageCache<TileKey>()
    /// 放大字母图层的范围：底子和投影在 popupBaseView，这里只有字周围的一小块。
    private func popupFrame(for k: Key, look: KeysLook) -> CGRect {
        let head = popupHead(for: k), l = popupLabel(for: k, look: look)
        return glyphRect(l.ink, on: shadowBase(.popup, in: head, scale: keysView.scale), in: head)
    }

    /// 离屏画一张放大字母（和 popupView 现画的一样：图从范围左上角开始）。
    private func renderPopup(_ key: Key, look: KeysLook, frame: CGRect, scale: CGFloat) -> CGImage? {
        guard let ctx = PaintView.makeBitmap(size: frame.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        PaintView.draw(in: ctx, rect: CGRect(origin: .zero, size: frame.size), scale: scale) { _ in
            NSGraphicsContext.current?.cgContext.translateBy(x: -frame.minX, y: -frame.minY)
            self.drawPopup(for: key, look: look)
        }
        return ctx.makeImage()
    }

    /// 放大字母的“头”：比键宽一半、高 1.25 倍，压在键的上方，左右不出键盘。
    /// 弹出的放大字母（新版 iOS 的样子）：一块单独的圆角块，比键宽、高，底边贴在被按的键上方一点，盖住上一排的键。
    private func popupHead(for key: Key) -> CGRect {
        let r = keyRect(key)
        let w = r.width * 1.35, h = r.height * 1.55
        var x = r.midX - w / 2
        x = min(max(x, pad * 0.5), bounds.width - pad * 0.5 - w)
        return CGRect(x: x, y: r.minY - unit * 0.06 - h, width: w, height: h)
    }

    private func drawPopup(for key: Key, look: KeysLook) {
        guard key.isChar else { return }
        drawShadowBase(.popup, in: popupHead(for: key))
        let l = popupLabel(for: key, look: look)
        NSAttributedString(string: l.text, attributes: [.font: l.font, .foregroundColor: theme.popupText]).draw(at: l.origin)
    }

    /// 放大字母的字、字体、画在哪（draw(at:) 的点）和墨迹范围。
    /// 按字形本身居中（按整行高度居中时，下伸部分的空间让字母看起来偏下）：小写字母按 x 高度，
    /// 大写字母、数字、标点按大写高度，让这段高度的中间落在方块中间。视图是翻转坐标，draw(at:) 的点是行的左上角。
    private func popupLabel(for key: Key, look: KeysLook) -> (text: String, font: NSFont, origin: CGPoint, ink: CGRect) {
        let text = look.shift != .off ? key.label.uppercased() : key.label
        let size = unit * 0.82 * fontScale, weight: NSFont.Weight = theme.labelWeight == .bold ? .bold : .regular
        let box = inkBox(text, size: size, weight: weight), font = keyFont(size, weight: weight), head = popupHead(for: key)
        let lower = text.first.map { $0.isLowercase } ?? false
        let baseline = head.midY + (lower ? font.xHeight : font.capHeight) / 2
        let origin = CGPoint(x: head.midX - box.size.width / 2, y: baseline - font.ascender)
        return (text, font, origin, box.ink.offsetBy(dx: origin.x, dy: origin.y))
    }

    /// 弹出的键变了：换位置、重画；没有就藏起来。
    private func updatePopup() {
        guard let k = popupKey else {
            if shownPopup != nil { shownPopup = nil; popupView.isHidden = true }
            popupBaseView.isHidden = true
            return
        }
        let id = "\(k.label)|\(k.frame)|\(currentLook)|\(theme.name)|\(fontScale)"
        guard id != shownPopup else { return }
        shownPopup = id
        popupView.frame = popupFrame(for: k, look: currentLook)
        showBase(popupBaseView, shadowBase(.popup, in: popupHead(for: k), scale: keysView.scale), under: popupView)
        popupView.needsDisplay = true
        popupView.isHidden = false
    }

    // MARK: - 实时首选气泡（大屏模式）

    /// 气泡里的字和位置（视图坐标，气泡底边中点在指针上方）。
    private var bubbleText: String?
    private var bubbleAnchor = CGPoint.zero
    private lazy var bubbleView: PaintView = {
        let v = PaintView { [unowned self] _ in
            guard let text = self.bubbleText, let ctx = NSGraphicsContext.current?.cgContext else { return }
            let f = self.bubbleView.frame
            ctx.translateBy(x: -f.minX, y: -f.minY)
            self.drawBubble(text, at: self.bubbleRect)
        }
        v.name = "实时首选"
        return v
    }()

    private var bubbleAttrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: unit * 0.34 * fontScale, weight: theme.labelWeight == .bold ? .heavy : .semibold), .foregroundColor: theme.bubbleText]
    }

    /// 气泡的范围：文字加内边距，底边在指针上方 0.62 个键宽，左右不出键盘。
    private var bubbleRect: CGRect {
        guard let text = bubbleText else { return .null }
        let sz = NSAttributedString(string: text, attributes: bubbleAttrs).size()
        let w = sz.width + unit * 0.36, h = sz.height + unit * 0.1
        var x = bubbleAnchor.x - w / 2
        x = min(max(x, pad), bounds.width - pad - w)
        let y = max(pad, bubbleAnchor.y - unit * 0.62 - h)
        // 左上角对齐到整像素：只挪位置时不重画，图里的内容和新位置要严丝合缝。
        let sc = keysView.scale
        return CGRect(x: (x * sc).rounded() / sc, y: (y * sc).rounded() / sc, width: w, height: h)
    }

    private func drawBubble(_ text: String, at r: CGRect) {
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow()
        sh.shadowColor = NSColor(white: 0, alpha: 0.35)
        sh.shadowBlurRadius = unit * 0.15
        sh.shadowOffset = NSSize(width: 0, height: -unit * 0.05)
        sh.set()
        theme.bubbleFill.setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height * 0.32, yRadius: r.height * 0.32).fill()
        NSGraphicsContext.restoreGraphicsState()
        drawCentered(text, attrs: bubbleAttrs, in: r)
    }

    /// 更新气泡：字变了重画；只是挪位置时只改图层位置，不重画。
    private func setBubble(_ text: String?, anchor: CGPoint? = nil) {
        if let anchor { bubbleAnchor = anchor }
        let changed = text != bubbleText
        bubbleText = text
        guard text != nil else { bubbleView.isHidden = true; return }
        // 图层范围比气泡大一圈（投影），对齐到整像素。
        let s = keysView.scale
        let r = bubbleRect.insetBy(dx: -unit * 0.25, dy: -unit * 0.25)
        let px = CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s).integral
        let frame = CGRect(x: px.minX / s, y: px.minY / s, width: px.width / s, height: px.height / s)
        if changed || frame.size != bubbleView.frame.size { bubbleView.needsDisplay = true }
        else if frame.origin != bubbleView.frame.origin {
            // 只挪位置：内容按新位置画（气泡相对图层的位置不变），不用重画。
        }
        bubbleView.frame = frame
        bubbleView.isHidden = false
    }

    /// 实时首选在哪里识别：默认后台队列，结果回主线程。测速时换成手动完成。
    var runPreview: (_ work: @escaping () -> (text: String, hint: String?)?, _ done: @escaping ((text: String, hint: String?)?) -> Void) -> Void = { work, done in
        KeyboardView.previewQueue.async {
            let r = work()
            DispatchQueue.main.async { done(r) }
        }
    }
    private static let previewQueue = DispatchQueue(label: "SwipeBoard.LivePreview", qos: .userInteractive)
    private var previewBusy = false
    /// 这一笔的编号：松手或开始下一笔后，迟到的预览结果不再显示。
    private var strokeSerial = 0
    private var previewedCount = 0

    /// 实时首选的限频（见 LivePreviewThrottle）。测速换成别的。
    var livePreviewThrottle = LivePreviewThrottle.current
    /// 限频用的时钟和定时器，也给轨迹点记时间（swipeTimes）。窗口里是系统时钟，测速换成虚拟时钟。
    var liveClock = PrewarmClock()
    /// 上一次实时首选开始算的时刻、算到的最后一个点（键盘坐标）；这一笔还没算过时是 nil。
    private var previewStartedAt: CFTimeInterval = 0
    private var previewedPoint: CGPoint?
    /// 最后一次收到移动的时刻。
    private var lastMoveAt: CFTimeInterval = 0
    /// 排着的补算定时器：哪一笔、到点的时刻（同一笔只留最早的一个）。
    private var previewCheck: (serial: Int, at: CFTimeInterval)?

    /// 滑动中：上一次预览算完了、轨迹又长了，就再算一次。限频打开时还要满足 LivePreviewThrottle 的条件，
    /// 不满足就排一个定时器到点再看（停手不动时最后的位置照样补算）。
    private func updateLivePreview() {
        guard bigScreen.liveTopOn, isSwiping, !previewBusy, swipeUnits.count > previewedCount, swipeUnits.count >= 3 else { return }
        // 上一笔还在识别（Shift、上一个词都还没更新）：等它出字后再算，免得预览和松手的结果不一样。
        if controller.isRecognizing {
            let serial = strokeSerial
            controller.whenIdle { [weak self] in if self?.strokeSerial == serial { self?.updateLivePreview() } }
            return
        }
        let now = liveClock.now()
        if let last = previewedPoint, let cur = swipeUnits.last {
            let wait = livePreviewThrottle.wait(now: now, startedAt: previewStartedAt, lastMoveAt: lastMoveAt,
                                                moved: cur.distance(to: last))
            if wait > 0 { schedulePreviewCheck(at: now + wait); return }
        }
        previewBusy = true
        previewedCount = swipeUnits.count
        previewedPoint = swipeUnits.last
        previewStartedAt = now
        let serial = strokeSerial
        runPreview(controller.previewWork(swipeUnits, times: swipeTimes)) { [weak self] r in
            guard let self else { return }
            self.previewBusy = false
            // 迟到的结果（已经松手、开始了下一笔，或关掉了实时首选）不显示；下一笔还没算过的话补一次。
            guard serial == self.strokeSerial, self.isSwiping, self.bigScreen.liveTopOn else { self.updateLivePreview(); return }
            self.setBubble(Self.bubbleText(for: r), anchor: self.trail.last ?? self.bubbleAnchor)
            self.updateLivePreview()
        }
    }

    /// 限频没到点：排一个定时器到 at 再看一次。已经排了更早或同一时刻的就不再排。
    private func schedulePreviewCheck(at t: CFTimeInterval) {
        let serial = strokeSerial
        if let p = previewCheck, p.serial == serial, p.at <= t + 1e-6 { return }
        previewCheck = (serial, t)
        liveClock.after(max(0, t - liveClock.now())) { [weak self] in
            guard let self else { return }
            if let p = self.previewCheck, p.serial == serial, p.at == t { self.previewCheck = nil }
            // 已经松手或开始了下一笔：不算（下一笔有自己的定时器）。
            guard serial == self.strokeSerial else { return }
            self.updateLivePreview()
        }
    }

    /// 识别结果在气泡里显示的字：中文有提示（拼音对应的汉字，几个用 / 分开）时显示第一个。
    static func bubbleText(for r: (text: String, hint: String?)?) -> String? {
        r.map { $0.hint.map { h in h.split(separator: "/").first.map(String.init) ?? h } ?? $0.text }
    }

    private func drawHandles(_ u: CGFloat) {
        let active = windowDrag == .move
        (active ? theme.pill.withAlphaComponent(min(1, theme.pill.alphaComponent * 2)) : theme.pill).setFill()
        let pill = CGRect(x: bounds.midX - u * 0.6, y: pad + u * 0.08, width: u * 1.2, height: u * 0.09)
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        // 两个角上的按钮（右上缩放、左上隐藏）：图标放在角上小方块的中间，中线和拖动条对齐。
        // 悬停、按着时图标变亮（不画底色）。
        let gripColor = windowDrag == .resize || hoverButton == .grip ? hoverIcon : theme.grip
        let hideColor = hidePressed || hoverButton == .hide ? hoverIcon : theme.grip
        for (b, name, color) in [(TopButton.grip, "arrow.up.left.and.arrow.down.right", gripColor), (.hide, "minus", hideColor)] {
            let box = cornerBox(right: b == .grip)
            if b == .grip {
                drawResizeArc(in: box, color: color, u: u)
            } else if let sym = symbol(name, size: u * 0.22, weight: .semibold, color: color) {
                let sz = sym.size
                sym.draw(in: CGRect(x: box.midX - sz.width / 2, y: box.midY - sz.height / 2, width: sz.width, height: sz.height))
            }
        }
    }

    /// 右上角的缩放手柄：一段和窗口圆角同向的四分之一圆弧（类似 iPadOS 窗口角上的缩放弧）。
    /// 弧线所占范围的中心放在方块中心，和左上角“−”的中心左右对称、高度一致（视觉重心对齐）；
    /// 圆心在窗口圆角圆心的同一条对角线上，弧线和窗口边缘的距离大致均匀。
    private func drawResizeArc(in box: CGRect, color: NSColor, u: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = u * 0.17
        // 视图是翻转坐标（y 向下）：圆弧从正上方（-90°）到正右方（0°），外接框是 (圆心.x, 圆心.y - r) 到 (圆心.x + r, 圆心.y)。
        let center = CGPoint(x: box.midX - r / 2, y: box.midY + r / 2)
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(u * 0.04)
        ctx.setLineCap(.round)
        ctx.addArc(center: center, radius: r, startAngle: -.pi / 2, endAngle: 0, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 候选栏的文字（撤销、麦克风按钮在 drawTopBase 里，先画）。
    private func drawCandidates(_ u: CGFloat) {
        systemRects = []
        if let notice, !deleteMode {
            drawCentered(notice, attrs: [.font: NSFont.systemFont(ofSize: u * 0.3, weight: .medium), .foregroundColor: theme.subtext], in: messageRow)
            return
        }
        if deleteMode {
            // 滑动删词中：显示将要删掉的文字（读不到时只显示词数）。
            var text: String
            var quiet = deleteCount == 0
            let font = NSFont.systemFont(ofSize: u * 0.36, weight: .medium)
            if deleteCount == 0 {
                text = tr("松手取消", "Release to cancel")
            } else if deletePreview == "" {
                // 选区是空的（文本框本来就空）：松手什么都不删，也不会提供撤销。
                text = tr("没有可删除的文字", "Nothing to delete")
                quiet = true
            } else if let p = deletePreview {
                // 按候选栏的宽度截断，保留开头（往左滑时变化的是删除范围的起点）。
                let body = p.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                text = Self.fit(tr("将删除：", "Delete: "), body, width: messageRow.width - u * 0.4, font: font)
            } else {
                text = tr("将删除 \(deleteCount) 个词", deleteCount == 1 ? "Delete 1 word" : "Delete \(deleteCount) words")
            }
            drawCentered(text, attrs: [.font: font, .foregroundColor: quiet ? theme.subtext : NSColor.systemRed], in: messageRow)
            return
        }
        if expanded {
            drawChoiceHeader()
        } else if showsChineseSuggestions {
            drawChineseSuggestions()
        } else if controller.usingDirectChinese && !topCleared {
            if showsDirectChoices { drawChineseSuggestions() }
            let spelling = controller.chineseSpelling
            let page = controller.chinesePage, count = controller.chinesePages
            let caption = controller.chineseAtLimit ? "已到 8 笔，请选字或退格" : spelling.isEmpty ? "独立中文" :
                count == 0 ? spelling + " · 继续拼写或退格" :
                spelling + (controller.chinesePartial ? " · 先选前段" : "") + "  \(page + 1)/\(count)"
            drawChineseFooter(caption, page: page, count: count, size: u)
        } else if showsSystem {
            drawSystemCandidates(u)
            drawOwnCandidates(u, in: subRow, small: true)
        } else if barCandidates.isEmpty, !barPredictions.isEmpty {
            drawPredictions(u)
        } else {
            drawOwnCandidates(u, in: mainRow, small: false)
        }
    }

    // 系统字体回退到汉字时，字形中心比排版框中心稍低。只校正绘制，不移动点击范围。
    private func chineseTextOffset(_ size: CGFloat) -> CGFloat { -size * 0.04 }

    private var chineseFooter: CGRect {
        subRow.divided(atDistance: 0.30 * unit, from: .maxYEdge).slice
    }

    /// 系统候选：从左到右排，带编号（和数字键对应），放不下的不画；放得下的一组整体居中。
    private func drawSystemCandidates(_ u: CGFloat) {
        let row = mainRow
        let font = NSFont.systemFont(ofSize: u * 0.42)
        let numFont = NSFont.systemFont(ofSize: u * 0.22, weight: .semibold)
        let minGap = u * 0.35
        var items: [(num: NSAttributedString, word: NSAttributedString, w: CGFloat)] = []
        var total: CGFloat = 0
        for (i, text) in systemCandidates.enumerated() where i < 10 {
            let num = NSAttributedString(string: i < 9 ? "\(i + 1)" : "0", attributes: [
                .font: numFont, .foregroundColor: theme.systemNumber])
            let word = NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: i == 0 ? theme.accentText : theme.systemText])
            let w = num.size().width + u * 0.08 + word.size().width
            guard total + (items.isEmpty ? 0 : minGap) + w <= row.width else { break }
            total += (items.isEmpty ? 0 : minGap) + w
            items.append((num, word, w))
        }
        // 放得下的候选均匀铺满整行（间隔相等，两头贴着撤销和麦克风按钮让出的位置），和下面三等分的小字行一样整齐；
        // 候选少时间隔最多 1.2 个键宽，整组居中。
        let words = items.reduce(0) { $0 + $1.w }
        let spread = items.count > 1 ? min(u * 1.2, (row.width - words) / CGFloat(items.count - 1)) : 0
        let used = words + spread * CGFloat(max(0, items.count - 1))
        // 灰色的“1”比末尾的汉字窄且淡。整行稍向左移，点击范围跟着文字走。
        var x = row.midX - used / 2 - unit * 0.06
        let gap = spread
        for it in items {
            // 点击范围包括右边的间隔一半和左边的一半，相邻的候选之间没有空隙。
            systemRects.append(CGRect(x: x - gap / 2, y: row.minY, width: it.w + gap, height: row.height))
            let top = row.midY - it.word.size().height / 2 + chineseTextOffset(font.pointSize)
            it.num.draw(at: CGPoint(x: x, y: top + u * 0.04))
            it.word.draw(at: CGPoint(x: x + it.num.size().width + u * 0.08, y: top))
            x += it.w + gap
        }
    }

    // 只有完全上屏后才补标点，不能挤掉待选的汉字或拼音。
    private var showsChineseSuggestions: Bool {
        !topCleared && !showsSystem && barCandidates.isEmpty && controller.hasConfirmedChinese
    }
    private var showsDirectChoices: Bool { controller.usingDirectChinese && !barCandidates.isEmpty }
    private var canExpand: Bool {
        !dictationActive && controller.language.kind == .pinyin && !controller.suppressOutput &&
            (showsSystem || !barCandidates.isEmpty || (showsChineseSuggestions && !barPredictions.isEmpty))
    }
    private var expansion: (revision: Int, page: Int)?
    var expanded: Bool { canExpand && expansion?.revision == controller.chineseRevision }
    private var accessorySymbol: String {
        if dictationActive { return "mic.fill" }
        return canExpand ? (expanded ? "chevron.up" : "chevron.down") : "mic"
    }

    struct SuggestionRow {
        let font: NSFont
        let items: [(index: Int, word: String, rect: CGRect)]
    }

    // 按词宽排，绘制和命中共用。标点只占剩余位置，展开后另列在下方。
    func suggestionRow() -> SuggestionRow {
        let words = showsDirectChoices ? barCandidates : barPredictions + InputController.chinesePunctuation
        let row = mainRow
        let font = NSFont.systemFont(ofSize: unit * 0.38 * fontScale, weight: .medium)
        var widths: [CGFloat] = []
        var used: CGFloat = 0
        for word in words.prefix(8) {
            let text = (word as NSString).size(withAttributes: [.font: font]).width
            let width = min(row.width, max(unit * 0.78, text + unit * 0.25))
            if used + width > row.width { break }
            widths.append(width)
            used += width
        }
        let extra = min(unit * 0.65, (row.width - used) / CGFloat(max(1, widths.count)))
        var x = row.minX
        let items = widths.indices.map { i in
            let rect = CGRect(x: x, y: row.minY, width: widths[i] + extra, height: row.height)
            x = rect.maxX
            return (i, words[i], rect)
        }
        return SuggestionRow(font: font, items: items)
    }

    private func drawChineseSuggestions() {
        let layout = suggestionRow()
        for (i, word, rect) in layout.items {
            let first = i == 0 && (showsDirectChoices || !barPredictions.isEmpty)
            if first {
                let chip = rect.insetBy(dx: unit * 0.025, dy: unit * 0.045)
                theme.candidateText.withAlphaComponent(0.15).setFill()
                NSBezierPath(roundedRect: chip, xRadius: unit * 0.18, yRadius: unit * 0.18).fill()
            }
            drawFitted(word, attrs: [.font: layout.font, .foregroundColor: first ? theme.keyText : theme.candidateText],
                       in: rect.offsetBy(dx: 0, dy: chineseTextOffset(layout.font.pointSize)))
        }
    }

    // 展开时整片替换按键层，不动键盘的窗口、焦点和候选快照。
    private lazy var choiceView: PaintView = {
        let v = PaintView { [unowned self] _ in self.drawChoicePanel() }
        v.name = "展开候选"
        v.isHidden = true
        return v
    }()

    private func syncChoicePanel() {
        if !canExpand { expansion = nil }
        let open = expanded
        if choiceView.isHidden == open {
            choiceView.isHidden = !open
            keysView.isHidden = open
            tilesView.isHidden = open
            trailView.isHidden = open
            if open {
                hoverKey = nil
                trailView.clear()
                setBubble(nil)
            } else {
                choiceView.layer?.contents = nil
            }
        }
        if open { choiceView.needsDisplay = true }
    }

    private var panelWords: [String] {
        if showsSystem { return systemCandidates }
        if showsDirectChoices { return controller.allChineseChoices }
        if showsChineseSuggestions { return barPredictions }
        return barCandidates
    }

    // 展开后按词长选择列数。独立中文的 36 个单字能同屏放下，长词保留更宽的格子。
    struct ChoiceLayout {
        let frame: CGRect
        let columns: Int
        let rows: Int
        let page: Int
        let count: Int
        var capacity: Int { columns * rows }
        var pages: Int { (count + capacity - 1) / capacity }
        var indices: Range<Int> { (page * capacity)..<min(count, (page + 1) * capacity) }
        func cell(_ index: Int) -> CGRect {
            let slot = index % capacity
            let w = frame.width / CGFloat(columns), h = frame.height / CGFloat(rows)
            return CGRect(x: frame.minX + CGFloat(slot % columns) * w, y: frame.minY + CGFloat(slot / columns) * h, width: w, height: h)
        }
    }

    var choiceLayout: ChoiceLayout {
        let words = panelWords
        let count = words.count
        let longest = words.map(\.count).max() ?? 0
        let columns: Int
        if count <= 9 || longest >= 6 { columns = 3 }
        else if count <= 20 || longest == 5 { columns = 4 }
        else { columns = longest == 4 ? 5 : 6 }
        let rows = max(3, min(showsChineseSuggestions ? 5 : 6, (count + columns - 1) / columns))
        let bottom = showsChineseSuggestions ? punctuationCell(0).minY : bounds.height - pad
        let frame = CGRect(x: pad, y: mainRow.maxY, width: bounds.width - 2 * pad, height: bottom - mainRow.maxY)
        let page = min(expansion?.page ?? 0, max(0, (count - 1) / (columns * rows)))
        return ChoiceLayout(frame: frame, columns: columns, rows: rows, page: page, count: count)
    }

    func punctuationCell(_ i: Int) -> CGRect {
        let w = (bounds.width - 2 * pad) / CGFloat(InputController.chinesePunctuation.count)
        return CGRect(x: pad + CGFloat(i) * w, y: bounds.height - pad - unit, width: w, height: unit)
    }

    func panelPager(_ delta: Int) -> CGRect {
        let w = unit * 0.95
        return CGRect(x: mainRow.maxX - (delta < 0 ? 3 : 1) * w, y: mainRow.minY, width: w, height: mainRow.height)
    }

    private func drawChoiceHeader() {
        let grid = choiceLayout
        let title = showsChineseSuggestions ? "联想" : showsDirectChoices ? controller.chineseSpelling :
            showsSystem ? "系统拼音" : "拼音候选"
        let font = NSFont.systemFont(ofSize: unit * 0.29, weight: .medium)
        let titleArea = CGRect(x: pad + unit * 0.24, y: mainRow.minY,
                               width: (grid.pages > 1 ? panelPager(-1).minX : mainRow.maxX) - pad - unit * 0.24, height: mainRow.height)
        let text = Self.fit("", title, width: titleArea.width, font: font)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.subtext]
        let height = (text as NSString).size(withAttributes: attrs).height
        (text as NSString).draw(at: CGPoint(x: titleArea.minX, y: titleArea.midY - height / 2), withAttributes: attrs)
        if grid.pages > 1 {
            for delta in [-1, 1] {
                let active = (0..<grid.pages).contains(grid.page + delta)
                drawCentered(delta < 0 ? "‹" : "›", attrs: [.font: NSFont.systemFont(ofSize: unit * 0.48),
                             .foregroundColor: theme.candidateText.withAlphaComponent(active ? 1 : 0.25)], in: panelPager(delta))
            }
            drawCentered("\(grid.page + 1)/\(grid.pages)", attrs: attrs, in: panelPager(0).offsetBy(dx: -unit * 0.95, dy: 0))
        }
    }

    private func drawChoicePanel() {
        guard expanded else { return }
        let grid = choiceLayout
        let words = panelWords
        let size = min(unit * 0.41 * fontScale, grid.cell(0).height * 0.54)
        func rule(_ y: CGFloat) {
            theme.separator.setFill()
            CGRect(x: pad + unit * 0.14, y: y, width: grid.frame.width - unit * 0.28, height: max(0.5, unit * 0.009)).fill()
        }
        for i in grid.indices {
            let rect = grid.cell(i)
            if i % grid.columns == 0 { rule(rect.minY) }
            let active = pressedChoice == .word(i)
            if active || i == 0 {
                theme.candidateText.withAlphaComponent(active ? 0.26 : 0.12).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: unit * 0.09, dy: unit * 0.09),
                             xRadius: unit * 0.17, yRadius: unit * 0.17).fill()
            }
            // 四字词在大字号下也优先给足整词宽度，避免恰好卡在字号取整的边缘。
            let textSize = min(size, (rect.width - 0.34 * unit) / CGFloat(max(1, min(6, words[i].count))))
            drawFitted(words[i], attrs: [.font: NSFont.systemFont(ofSize: textSize, weight: i == 0 ? .semibold : .regular),
                                        .foregroundColor: theme.candidateText],
                       in: rect.insetBy(dx: unit * 0.06, dy: 0).offsetBy(dx: 0, dy: chineseTextOffset(textSize)))
        }
        if showsChineseSuggestions {
            rule(punctuationCell(0).minY)
            for (i, mark) in InputController.chinesePunctuation.enumerated() {
                drawCentered(mark, attrs: [.font: NSFont.systemFont(ofSize: unit * 0.4),
                             .foregroundColor: pressedChoice == .mark(i) ? theme.accentText : theme.candidateText], in: punctuationCell(i))
            }
        }
    }

    private enum PanelAction: Equatable { case word(Int), mark(Int), page(Int), collapse, blank }
    private var pressedChoice: PanelAction?

    private func panelAction(at p: CGPoint) -> PanelAction {
        if topButton(at: p) == .mic { return .collapse }
        let grid = choiceLayout
        if grid.pages > 1 {
            for d in [-1, 1] where panelPager(d).contains(p) && (0..<grid.pages).contains(grid.page + d) { return .page(d) }
        }
        if let i = grid.indices.first(where: { grid.cell($0).contains(p) }) { return .word(i) }
        if showsChineseSuggestions, let i = InputController.chinesePunctuation.indices.first(where: { punctuationCell($0).contains(p) }) {
            return .mark(i)
        }
        return .blank
    }

    private func pickPanelAction(_ action: PanelAction) {
        switch action {
        case .blank: return
        case .page(let d): expansion = (controller.chineseRevision, choiceLayout.page + d)
        case .collapse: expansion = nil
        case .mark(let i):
            expansion = nil
            controller.pickChinesePunctuation(i)
        case .word(let i):
            expansion = nil
            if showsSystem { onPickSystem?(i) }
            else if showsDirectChoices { controller.pickChineseChoice(i) }
            else if showsChineseSuggestions { controller.pickPrediction(i) }
            else { controller.pickCandidate(i); afterInput?() }
        }
    }

    private func drawChineseFooter(_ caption: String, page: Int, count: Int, size u: CGFloat) {
        let font = NSFont.systemFont(ofSize: min(u * 0.22, unit * 0.23), weight: .medium)
        let footer = chineseFooter
        drawFitted(caption, attrs: [.font: font, .foregroundColor: theme.subtext],
                   in: count > 1 ? slot(1, in: footer) : footer)
        if page > 0 { drawCentered("‹ 上一页", attrs: [.font: font, .foregroundColor: theme.accentText], in: slot(0, in: footer)) }
        if page + 1 < count { drawCentered("下一页 ›", attrs: [.font: font, .foregroundColor: theme.accentText], in: slot(2, in: footer)) }
    }

    /// 英文下一个词推荐：和候选一样三等分，都用普通的候选文字颜色（没有“选中”的）。
    private func drawPredictions(_ u: CGFloat) {
        let preds = barPredictions
        for i in 0..<3 {
            let r = slot(i, in: mainRow)
            if i > 0 {
                theme.separator.setFill()
                NSRect(x: r.minX, y: r.minY + r.height * 0.2, width: max(1, u * 0.02), height: r.height * 0.6).fill()
            }
            guard i < preds.count else { continue }
            drawFitted(preds[i], attrs: [.font: NSFont.systemFont(ofSize: u * 0.42), .foregroundColor: theme.candidateText], in: r)
        }
    }

    /// 我们自己的候选（英文单词，或拼音）。small 为 true 时画成一行小字。
    private func drawOwnCandidates(_ u: CGFloat, in row: CGRect, small: Bool) {
        let cands = barCandidates
        for i in 0..<3 {
            let r = slot(i, in: row)
            if i > 0 {
                theme.separator.setFill()
                NSRect(x: r.minX, y: r.minY + r.height * 0.2, width: max(1, u * 0.02), height: r.height * 0.6).fill()
            }
            guard i < cands.count else { continue }
            let selected = i == controller.selectedCandidate
            let color = selected ? theme.accentText : (small ? theme.subtext : theme.candidateText)
            if small {
                // 次候选行：拼音 + 对应的常用字，一行小字。
                let text = controller.label(at: i) + (controller.hint(at: i).map { "  " + ($0.split(separator: "/").first.map(String.init) ?? $0) } ?? "")
                drawFitted(text, attrs: [.font: NSFont.systemFont(ofSize: u * 0.24, weight: selected ? .semibold : .regular),
                                           .foregroundColor: color], in: r)
            } else if let hint = controller.hint(at: i) {
                // 拼音候选（读不到系统候选时）：上面是常用汉字，下面是拼音。
                let top = r.divided(atDistance: r.height * 0.62, from: .minYEdge)
                drawFitted(hint.replacingOccurrences(of: "/", with: " · "), attrs: [
                    .font: NSFont.systemFont(ofSize: u * 0.32, weight: selected ? .bold : .regular), .foregroundColor: color],
                    in: top.slice.offsetBy(dx: 0, dy: u * 0.05))
                drawFitted(controller.label(at: i), attrs: [
                    .font: NSFont.systemFont(ofSize: u * 0.2), .foregroundColor: color.withAlphaComponent(0.75)],
                    in: top.remainder.offsetBy(dx: 0, dy: -u * 0.03))
            } else {
                // 选中的候选：系统蓝的文字（中英文一样，2026-11-28 用户定），不加底色。
                drawFitted(cands[i], attrs: [
                    .font: NSFont.systemFont(ofSize: u * 0.42, weight: selected ? .semibold : .regular),
                    .foregroundColor: selected ? theme.selectedText : theme.candidateText], in: r)
            }
        }
    }

    /// 上次用的字号下地球图标的大小（和颜色无关）。
    private var globeIcon: (u: CGFloat, size: CGSize)?
    /// 地球键：上面是图标，下面是语言（在 label 里居中）。
    private func globeLayout(in r: CGRect, u: CGFloat) -> (icon: CGRect, label: CGRect) {
        let (top, bottom) = r.divided(atDistance: r.height * 0.58, from: .minYEdge)
        if globeIcon?.u != u { globeIcon = (u, symbol("globe", size: u * 0.32, weight: .regular, color: theme.keyText)?.size ?? .zero) }
        let s = globeIcon!.size
        return (CGRect(x: top.midX - s.width / 2, y: top.maxY - s.height - u * 0.02, width: s.width, height: s.height),
                CGRect(x: r.minX, y: bottom.minY, width: r.width, height: bottom.height * 0.8))
    }

    /// tile 不为 nil 时按删词、移动光标的状态换文字（按键小图层用）。
    private func drawLabel(for key: Key, in r: CGRect, u: CGFloat, look: KeysLook, tile: TileState?, color: NSColor,
                           weight: NSFont.Weight? = nil) {
        let w = weight ?? theme.labelWeight
        let small: [NSAttributedString.Key: Any] = [.font: keyFont(u * 0.3, weight: w == .regular ? .medium : w), .foregroundColor: color]
        let big: [NSAttributedString.Key: Any] = [.font: keyFont(u * 0.48, weight: w), .foregroundColor: color]
        switch key.action {
        case .char(let c):
            let text = look.shift != .off ? String(c).uppercased() : String(c)
            drawCentered(text, attrs: big, in: r)
        case .shift:
            drawCentered(look.shift == .locked ? "⇪" : "⇧", attrs: big, in: r)
        case .space:
            if let first = tile?.firstCandidate {
                drawFitted("选 " + first, attrs: big, in: r)
            } else {
                drawCentered(tile?.cursor == true ? tr("◀  移动光标  ▶", "◀  move cursor  ▶") : "space", attrs: small, in: r)
            }
        case .backspace where tile?.deleteCount != nil:
            let n = tile?.deleteCount ?? 0
            drawCentered(n > 0 ? tr("删 \(n) 词", "−\(n) word\(n == 1 ? "" : "s")") : tr("取消", "cancel"), attrs: small, in: r)
        case .globe:
            // 预留的语言键：地球图标 + 当前语言。
            let g = globeLayout(in: r, u: u)
            symbol("globe", size: u * 0.32, weight: .regular, color: color)?.draw(in: g.icon)
            let label: [NSAttributedString.Key: Any] = [.font: keyFont(u * 0.22, weight: .semibold), .foregroundColor: color.withAlphaComponent(0.8)]
            drawCentered(look.language, attrs: label, in: g.label)
        default:
            drawCentered(key.label, attrs: key.label.count > 1 ? small : big, in: r)
        }
    }


    /// prefix + body 放不下 width 时，截掉 body 的结尾换成“…”（二分找最多能放几个字）。
    static func fit(_ prefix: String, _ body: String, width: CGFloat, font: NSFont) -> String {
        func w(_ s: String) -> CGFloat { NSAttributedString(string: s, attributes: [.font: font]).size().width }
        if w(prefix + body) <= width { return prefix + body }
        let chars = Array(body)
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if w(prefix + String(chars[..<mid]) + "…") <= width { lo = mid } else { hi = mid - 1 }
        }
        return prefix + String(chars[..<lo]) + "…"
    }

    /// 候选格子里画一段文字：放得下照常居中；放不下先缩小字号（最多到 70%），还放不下就截断、末尾加“…”。
    /// 长候选（如一笔滑出三个词）不会挤出格子、和旁边的候选叠在一起。左右各留 0.08 键宽。
    private func drawFitted(_ s: String, attrs: [NSAttributedString.Key: Any], in r: CGRect) {
        let room = r.width - unit * 0.16
        guard room > 0, let font = attrs[.font] as? NSFont else { drawCentered(s, attrs: attrs, in: r); return }
        var a = attrs
        var str = NSAttributedString(string: s, attributes: a)
        if str.size().width > room {
            let k = max(0.7, room / str.size().width)
            a[.font] = NSFontManager.shared.convert(font, toSize: font.pointSize * k)
            str = NSAttributedString(string: s, attributes: a)
        }
        guard str.size().width > room else { drawCentered(s, attrs: a, in: r); return }
        var text = s
        while text.count > 1 {
            text.removeLast()
            let t = text.trimmingCharacters(in: .whitespaces) + "…"
            if NSAttributedString(string: t, attributes: a).size().width <= room { drawCentered(t, attrs: a, in: r); return }
        }
        drawCentered("…", attrs: a, in: r)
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
        if hideButton.contains(p) {
            hidePressed = true
            needsDisplay = true
        } else if resizeGrip.contains(p) {
            beginWindowDrag(.resize, at: screenPoint(event))
        } else if handleStrip.contains(p) {
            beginMove(with: event)
        } else {
            begin(at: p)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let tH = CACurrentMediaTime()
        defer { Self.handlerSeconds += CACurrentMediaTime() - tH }
        // 移动由系统拖动（KeyboardPanel.nativeMove），这里只把光标位置交给它算速度、查边缘，不挪窗口，
        // 否则两边会互相拉扯。
        if windowDrag == .move {
            // subtype 只记进拖动日志：看鼠标和三指拖移的拖动事件能不能分开（见 Fling）。
            let subtype = "\(event.subtype.rawValue)/\(event.cgEvent?.getIntegerValueField(.mouseEventSubtype) ?? -1)"
            (window as? KeyboardPanel)?.nativeTrack(time: event.timestamp, subtype: subtype)
            return
        }
        if hidePressed { return }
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
        if hidePressed {
            hidePressed = false
            needsDisplay = true
            if hideButton.contains(convert(event.locationInWindow, from: nil)) { onHide?() }
            return
        }
        if windowDrag != nil {
            (window as? KeyboardPanel)?.dragEnd(at: screenPoint(event), time: event.timestamp)
            windowDrag = nil
            needsDisplay = true
            return
        }
        end(at: convert(event.locationInWindow, from: nil))
    }

    /// 按下顶部横条：交给系统拖动窗口（KeyboardPanel.nativeMove），松手后清掉 windowDrag。
    func beginMove(with event: NSEvent) {
        windowDrag = .move
        needsDisplay = true
        (window as? KeyboardPanel)?.nativeMove(with: event) { [weak self] in
            self?.windowDrag = nil
            self?.needsDisplay = true
        }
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
        // 等待期间点到旧图，连手势都不开始，免得取消上一笔排队的候选刷新。
        if heldSystemBar != nil && toUnit(p).y < KeyboardLayout.top { return }
        lastInput = prewarmClock.now()
        trailView.begin(at: p)
        isSwiping = false
        let up = toUnit(p)
        downUnit = up
        cursorMode = false
        deleteMode = false
        deleteCount = 0
        cursorAnchorX = up.x
        swipeUnits = [up]
        downTime = liveClock.now()
        lastMoveAt = downTime
        swipeTimes = [0]
        pressedChoice = expanded ? panelAction(at: p) : nil
        pressedKey = !expanded && up.y >= KeyboardLayout.top ? KeyboardLayout.key(at: up, layer: controller.layer) : nil
        if pressedKey != nil { expansion = nil }
        if let pressedKey, pressedKey.action != .space || spaceCandidate == nil { onStartInput?() }
        candidatesChanged = false
        pressedChineseRevision = controller.chineseRevision
        strokeSerial += 1
        previewedCount = 0
        previewedPoint = nil
        setBubble(nil)
        updateHover(at: p)
        needsDisplay = true
    }

    /// 大屏模式：记下光标所在的键（浮起）。
    private var hoverPoint: CGPoint?
    private func updateHover(at p: CGPoint?) {
        lastInput = prewarmClock.now()
        hoverPoint = p
        let k = bigScreen.focusOn && !expanded ? p.flatMap { hoverKeyAt($0) } : nil
        if k != hoverKey { hoverKey = k; syncKeys() }
    }

    private func hoverKeyAt(_ p: CGPoint) -> Key? {
        let up = toUnit(p)
        return up.y >= KeyboardLayout.top ? KeyboardLayout.key(at: up, layer: controller.layer) : nil
    }

    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        hoverArea = a
    }
    override func mouseMoved(with event: NSEvent) {
        guard downUnit == nil, windowDrag == nil else { return }
        let p = convert(event.locationInWindow, from: nil)
        hoverButton = topButton(at: p)
        if bigScreen.focusOn { updateHover(at: p) }
    }
    override func mouseExited(with event: NSEvent) {
        hoverButton = nil
        guard downUnit == nil else { return }
        updateHover(at: nil)
    }

    func move(to p: CGPoint) {
        lastInput = prewarmClock.now()
        guard let start = downUnit, pressedChoice == nil else { return }
        let up = toUnit(p)
        swipeUnits.append(up)
        lastMoveAt = liveClock.now()
        swipeTimes.append((lastMoveAt - downTime) * 1000)
        trailView.add(p)
        if !isSwiping, controller.layer == .letters, pressedKey?.isLetter == true,
           up.distance(to: start) > swipeThreshold {
            isSwiping = true
        }
        // 按住退格往左滑：选要删几个词，松手再删（仿 Gboard）。
        if pressedKey?.action == .backspace || deleteMode {
            trailView.clear()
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
            trailView.clear()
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
        updateHover(at: p)
        // 实时首选：气泡跟着指针走（只挪位置），识别完了换字。
        if bubbleText != nil { setBubble(bubbleText, anchor: p) } else { bubbleAnchor = p }
        updateLivePreview()
        // 滑动中候选栏不变，只同步按键层（按下的键可能换了），轨迹层由 trailView 自己更新。
        syncKeys()
    }

    /// 一笔结束（松手或收起时取消）：清掉按下的状态，这一笔的编号作废（迟到的实时首选不显示）。
    private func clearGesture() {
        pressedChoice = nil
        downUnit = nil
        pressedKey = nil
        isSwiping = false
        cursorMode = false
        deleteMode = false
        deleteCount = 0
        strokeSerial += 1
    }

    /// 滑动删词结束，松手（commit）和收起时取消共用：问 App 焦点还在不在开始时的 App（同时清掉删词目标、作废迟到的预览），
    /// 松手时删掉选区，取消时取消选区；焦点换了 App、读到选区是空的，都什么按键都不发（见 commitDelete / cancelDelete）。
    /// 读到的选区是空字符串：没选中任何东西（文本框是空的），松手时不删也不提供撤销。读不到（nil）时照常处理。
    private func finishDelete(commit: Bool) {
        let sameTarget = finishDeleteTarget?() ?? true
        let empty = deletePreview == ""
        if commit {
            controller.commitDelete(sameTarget: sameTarget, selectionEmpty: empty)
        } else {
            controller.cancelDelete(sameTarget: sameTarget, selectionEmpty: empty)
        }
        if deletePreview != nil { deletePreview = nil }
    }

    func end(at p: CGPoint) {
        guard downUnit != nil else { return }
        lastInput = prewarmClock.now()
        var refresh = true
        defer {
            clearGesture()
            trailView.release()
            setBubble(nil)
            needsDisplay = true
            if refresh {
                let serial = strokeSerial
                controller.whenIdle { [weak self] in
                    if self?.strokeSerial == serial { self?.afterInput?() }
                }
            }
        }
        if heldSystemBar != nil { armBarTimeout(0.6) }
        if let action = pressedChoice {
            refresh = false
            guard expanded, !candidatesChanged, pressedChineseRevision == controller.chineseRevision,
                  action == panelAction(at: p) else { return }
            pickPanelAction(action)
            return
        }
        if isSwiping {
            controller.swipe(swipeUnits, times: swipeTimes)
            return
        }
        trailView.clear()
        if cursorMode { return }
        if deleteMode {
            finishDelete(commit: true)
            return
        }
        if pressedChineseRevision != controller.chineseRevision {
            if pressedKey == nil || pressedKey?.action == .space || pressedKey?.action == .backspace ||
                pressedKey?.action == .enter || pressedKey?.label.first?.isNumber == true { return }
        }
        // 按下后换了候选，不把这次点击解释成新候选、拼音替换或普通空格。
        if pressedKey?.action == .space, candidatesChanged || spaceCandidate != nil {
            refresh = false
            if !candidatesChanged { onPickSystem?(0) }
            return
        }
        // 点击：候选栏或键。
        if p.y < keysOrigin.y + KeyboardLayout.top * unit {
            if heldSystemBar != nil || candidatesChanged { refresh = false; return }
            if micRect.insetBy(dx: -unit * 0.08, dy: -unit * 0.12).contains(p) {
                if canExpand {
                    refresh = false
                    if notice == nil {
                        expansion = (controller.chineseRevision, 0)
                        if showsDirectChoices {
                            expansion = (controller.chineseRevision, controller.chinesePage * InputController.chinesePageSize / choiceLayout.capacity)
                        }
                    }
                } else { onDictation?() }
                return
            }
            if undoRect.insetBy(dx: -unit * 0.08, dy: -unit * 0.12).contains(p) { pressUndoButton(); return }
            if notice != nil { refresh = false; return }
            if showsDirectChoices || showsChineseSuggestions {
                refresh = false
                if showsDirectChoices && chineseFooter.contains(p) {
                    if slot(0, in: chineseFooter).contains(p) { controller.turnChinesePage(-1) }
                    if slot(2, in: chineseFooter).contains(p) { controller.turnChinesePage(1) }
                    return
                }
                guard let hit = suggestionRow().items.first(where: { $0.rect.contains(p) }) else { return }
                if showsDirectChoices { controller.pickCandidate(hit.index) }
                else if barPredictions.indices.contains(hit.index) { controller.pickPrediction(hit.index) }
                else { controller.pickChinesePunctuation(hit.index - barPredictions.count) }
                return
            }
            if showsSystem {
                if let i = systemRects.firstIndex(where: { $0.contains(p) }) { refresh = false; onPickSystem?(i); return }
                refresh = false
                for i in controller.candidates.indices.prefix(3) where slot(i, in: subRow).contains(p) {
                    holdSystemBar()
                    controller.pickCandidate(i)
                    refresh = true
                }
            } else if controller.candidates.isEmpty, !controller.predictions.isEmpty {
                for i in 0..<3 where slot(i, in: mainRow).contains(p) { controller.pickPrediction(i) }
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
    /// 检查用（--check-logic）：是不是正在移动窗口。
    var isMovingForCheck: Bool { windowDrag == .move }
    /// 测速用：现在有没有弹出放大字母。
    var popupShownForBench: Bool { !popupView.isHidden }

    /// 测速用：气泡里现在的字。
    var bubbleTextForBench: String? { bubbleText }
    /// 测速用：最近一次开始的实时首选算到第几个点（--bench-live-preview 查停手后最后的位置算了没有）。
    var previewedCountForBench: Int { previewedCount }

    /// 测速用：鼠标（没按下）移到键盘坐标 p（大屏模式的浮起）。
    func hoverForBench(unit p: CGPoint) { updateHover(at: unitToView(p)) }

    /// 测速用：点主候选行的第 i 个候选。
    func tapCandidateForBench(_ i: Int) {
        let rect: CGRect
        if expanded {
            guard choiceLayout.indices.contains(i) else { return }
            rect = choiceLayout.cell(i)
        } else if showsChineseSuggestions || showsDirectChoices {
            guard let item = suggestionRow().items.first(where: { $0.index == i }) else { return }
            rect = item.rect
        } else {
            rect = slot(i, in: mainRow)
        }
        let p = CGPoint(x: rect.midX, y: rect.midY)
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
        var last = first
        for p in pts.dropFirst() {
            if let t = snapshotTrailTime {
                snapshotTrailTime = t + Double(hypot(p.x - last.x, p.y - last.y) / (unit * Self.snapshotSwipeSpeed))
            }
            last = p
            move(to: p)
        }
        end(at: pts.last!)
    }
}

/// 不接收鼠标的容器（按键小图层放在里面）。
final class PassThroughView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 提前画图的时钟和定时器（见 KeyboardView.prewarmClock）。测速里换成虚拟时钟的子类。
class PrewarmClock {
    func now() -> CFTimeInterval { CACurrentMediaTime() }
    func after(_ delay: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: f) }
    /// 没有窗口也照常提前画（测速是离屏的）。
    var windowless: Bool { false }
    /// 调度里刚提前画完一张（测速的虚拟时钟按每张约 10 ms 往前走）。
    func didPrewarm() {}
}

/// 键盘的一层：不接收鼠标，内容由 paint 画。每次要重画时完整生成一张图交给图层（见 KeyboardView “分层重画”）。
final class PaintView: NSView {
    fileprivate(set) var paint: (NSRect) -> Void
    /// 有现成的图就直接用（按键底图按样子缓存）。参数是缩放倍数。尺寸和这一层现在需要的不一样时不用（见 updateLayer）。
    var cachedImage: ((CGFloat) -> CGImage?)?
    /// 现画了一张图之后调用（存进缓存）。
    var didRender: ((CGImage) -> Void)?
    var name = ""
    /// 图层里现在是哪张图（只有底子图层用，见 KeyboardView.showBase）。
    var imageID: AnyHashable?
    /// 没有窗口时（测速）用的缩放倍数。
    static var fallbackScale: CGFloat = 2
    /// 调试：环境变量 SWIPEBOARD_SLOWDRAW 设了时，超过 3 ms（值是数字时按这个毫秒数）的重画写到标准错误。
    static let logSlow = ProcessInfo.processInfo.environment["SWIPEBOARD_SLOWDRAW"] != nil
    static let logSlowSeconds = (Double(ProcessInfo.processInfo.environment["SWIPEBOARD_SLOWDRAW"] ?? "") ?? 3) / 1000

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
        usedBase = false
        // 缓存的图要和这次需要的像素尺寸一样（倍数变了、范围变了时缓存键可能没跟上），不一样当作没有。
        if let c = cachedImage?(s), c.width == Self.pixels(bounds.width, s), c.height == Self.pixels(bounds.height, s) {
            img = c; cached = true
        } else {
            img = render(scale: s)
            if let img { didRender?(img) }
        }
        layer.contents = img
        layer.contentsScale = s
        KeyboardView.drawCount += 1
        KeyboardView.drawSeconds += CACurrentMediaTime() - t
        if Self.logSlow, CACurrentMediaTime() - t > Self.logSlowSeconds {
            FileHandle.standardError.write(String(format: "%@ %@ %.2f ms%@\n", name, NSStringFromSize(bounds.size), (CACurrentMediaTime() - t) * 1000,
                                                  cached ? "（用缓存）" : usedBase ? "（铺底）" : "").data(using: .utf8)!)
        }
    }

    /// 有的话，生成图时先把它整张逐像素铺上（尺寸要和这次的位图一样），paint 里看 drawingOnBase 跳过已经在底上的部分。
    /// 只在生成图层的图时用；截图（draw）照常整个现画。
    var base: ((CGFloat) -> CGImage?)?
    private(set) var drawingOnBase = false
    /// 上一次 updateLayer 生成图时铺了底（调试输出、测速用）。
    private var usedBase = false
    var drewOnBase: Bool { usedBase }

    /// 按现在的内容生成一张图。
    func render(scale: CGFloat) -> CGImage? {
        guard let ctx = Self.makeBitmap(size: bounds.size, scale: scale, colorSpace: window?.colorSpace?.cgColorSpace) else { return nil }
        if let b = base?(scale), b.width == ctx.width, b.height == ctx.height {
            ctx.saveGState()
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(b, in: CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
            ctx.restoreGState()
            drawingOnBase = true
            usedBase = true
            defer { drawingOnBase = false }
            Self.draw(in: ctx, rect: bounds, scale: scale, clear: false, paint: paint)
        } else {
            Self.draw(in: ctx, rect: bounds, scale: scale, paint: paint)
        }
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

    /// 位图里的一块（像素，原点在左上角）复制成单独的图（CGImage.cropping 会一直攥着整张位图）。
    static func crop(_ ctx: CGContext, to c: CGRect) -> CGImage? {
        guard let part = ctx.makeImage()?.cropping(to: c), let out = makeBitmap(size: c.size, scale: 1, colorSpace: ctx.colorSpace) else { return nil }
        out.setBlendMode(.copy)
        out.interpolationQuality = .none
        out.draw(part, in: CGRect(origin: .zero, size: c.size))
        return out.makeImage()
    }

    /// 在位图上（先清空 rect，clear 为 false 时不清）用 paint 画。坐标是上下翻转的视图坐标。
    static func draw(in ctx: CGContext, rect r: CGRect, scale: CGFloat, clear: Bool = true, paint: (CGRect) -> Void) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: scale, y: -scale)
        if clear { ctx.clear(r) }
        ctx.clip(to: r)
        // NSGraphicsContext 是 autorelease 的，它拿着整张位图：没有 run loop 排空时（测速）不放掉就一直攒着（2026-11-29 测速进程 6 GB）。
        autoreleasepool {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            paint(r)
            NSGraphicsContext.restoreGraphicsState()
        }
        ctx.restoreGState()
    }

    /// 两张图逐字节比较，返回不同的像素数。尺寸、格式不同时返回总像素数。
    static func exactDiffPixels(_ a: CGImage, _ b: CGImage) -> Int {
        guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow, a.bitsPerPixel == 32, b.bitsPerPixel == 32,
              let da = a.dataProvider?.data, let db = b.dataProvider?.data,
              let pa = CFDataGetBytePtr(da), let pb = CFDataGetBytePtr(db) else { return max(a.width * a.height, b.width * b.height) }
        var n = 0
        for y in 0..<a.height {
            let row = y * a.bytesPerRow
            for i in stride(from: row, to: row + a.width * 4, by: 4)
            where pa[i] != pb[i] || pa[i + 1] != pb[i + 1] || pa[i + 2] != pb[i + 2] || pa[i + 3] != pb[i + 3] { n += 1 }
        }
        return n
    }

    /// 两张同尺寸的图逐像素比较，返回任一通道差超过 tolerance 的像素数（默认 8：差别明显的）。尺寸不同时返回总像素数。
    static func diffPixels(_ a: CGImage, _ b: CGImage, tolerance: Int = 8) -> Int {
        guard a.width == b.width, a.height == b.height,
              let da = a.dataProvider?.data, let db = b.dataProvider?.data,
              let pa = CFDataGetBytePtr(da), let pb = CFDataGetBytePtr(db), a.bytesPerRow == b.bytesPerRow else { return a.width * a.height }
        var n = 0
        for y in 0..<a.height {
            let row = y * a.bytesPerRow
            for x in 0..<a.width {
                let k = row + x * 4
                if abs(Int(pa[k]) - Int(pb[k])) > tolerance || abs(Int(pa[k + 1]) - Int(pb[k + 1])) > tolerance
                    || abs(Int(pa[k + 2]) - Int(pb[k + 2])) > tolerance || abs(Int(pa[k + 3]) - Int(pb[k + 3])) > tolerance { n += 1 }
            }
        }
        return n
    }
}

/// 一张图占的字节数。
func imageBytes(_ img: CGImage) -> Int { img.bytesPerRow * img.height }

/// 按字节数封顶的图片缓存，最近用过的排在后面，超出上限先丢最久没用的。
/// 每张图记下存进来时的“代”（KeyboardView.prewarmGen：键盘换了样子就加一）：提前画的图只能挤掉上一代的图，
/// 不会把这一代刚提前画好的挤掉（不然空闲时会一直画了又丢）。
struct ImageCache<ID: Hashable> {
    private var items: [ID: (image: CGImage, gen: Int)] = [:]
    /// 最久没用的在前。
    private var order: [ID] = []
    private(set) var bytes = 0
    var budget = 0
    var count: Int { items.count }

    func contains(_ k: ID) -> Bool { items[k] != nil }

    /// 取图，并记为最近用过。
    mutating func get(_ k: ID) -> CGImage? {
        guard let e = items[k] else { return nil }
        if order.last != k, let i = order.firstIndex(of: k) { order.remove(at: i); order.append(k) }
        return e.image
    }

    /// 现画的图：存进去，超出上限时丢掉最久没用的（这张除外）。
    mutating func store(_ img: CGImage, for k: ID, gen: Int) {
        insert(img, for: k, gen: gen)
        var i = 0
        while bytes > budget, i < order.count {
            if order[i] == k { i += 1; continue }
            remove(at: i)
        }
    }

    /// 提前画之前问一下：挤掉上一代的图后放得下 n 字节吗。
    func fits(_ n: Int, gen: Int) -> Bool {
        bytes + n - items.values.reduce(0) { $0 + ($1.gen < gen ? imageBytes($1.image) : 0) } <= budget
    }

    /// 提前画的图：只挤掉上一代的图（最久没用的先挤），挤不出地方就不存，返回 false。
    @discardableResult
    mutating func storePrewarmed(_ img: CGImage, for k: ID, gen: Int) -> Bool {
        let n = imageBytes(img)
        guard fits(n, gen: gen) else { return false }
        var i = 0
        while bytes + n > budget, i < order.count {
            if items[order[i]]!.gen < gen { remove(at: i) } else { i += 1 }
        }
        insert(img, for: k, gen: gen)
        return true
    }

    mutating func removeAll() { items = [:]; order = []; bytes = 0 }

    private mutating func insert(_ img: CGImage, for k: ID, gen: Int) {
        if let old = items[k] {
            bytes -= imageBytes(old.image)
            if let i = order.firstIndex(of: k) { order.remove(at: i) }
        }
        items[k] = (img, gen)
        order.append(k)
        bytes += imageBytes(img)
    }

    private mutating func remove(at i: Int) {
        let k = order.remove(at: i)
        if let e = items.removeValue(forKey: k) { bytes -= imageBytes(e.image) }
    }
}

private extension Key {
    var isChar: Bool { if case .char = action { return true } else { return false } }
}

/// 实时首选（大屏模式滑动中的气泡）多久识别一次。不限频时算完一次立刻排下一次，滑动中后台一直占着一个核，
/// 而气泡的字绝大多数时候不变（见 --bench-live-preview）。限频后：离上次开始至少隔 interval，
/// 并且指针离上次算到的位置移动了 distance 才再算；停住不动 interval 之后（或离上次开始已经 4 个 interval）
/// 不看移动距离，最后的位置照样补算，气泡最终的字和不限频时一样。松手的完整识别不受影响。
/// 调试：`-livePreviewInterval 毫秒`、`-livePreviewDistance 键宽`（启动参数或 defaults），interval 为 0 时不限频。
struct LivePreviewThrottle: Equatable {
    /// 两次开始之间至少隔多久（秒）。0：不限频。
    var interval: Double
    /// 离上次算到的位置至少移动多远（键宽）。
    var distance: CGFloat

    /// 2026-12-12 真机盲测：16 ms / 0.1 和不限频手感一样；33 ms / 0.15 气泡跟手稍差。
    static let standard = LivePreviewThrottle(interval: 0.016, distance: 0.1)
    static let off = LivePreviewThrottle(interval: 0, distance: 0)

    /// 停住多久算“停手”（之后不看移动距离）。
    var settle: Double { interval }
    /// 一直在慢慢挪（没停住也没挪够 distance）时，最多隔多久也算一次。
    var maxGap: Double { interval * 4 }

    /// 设置里的值（默认 standard）：`livePreviewInterval` 毫秒、`livePreviewDistance` 键宽。
    static let current: LivePreviewThrottle = {
        let d = UserDefaults.standard
        var t = standard
        if d.object(forKey: "livePreviewInterval") != nil { t.interval = max(0, d.double(forKey: "livePreviewInterval")) / 1000 }
        if d.object(forKey: "livePreviewDistance") != nil { t.distance = max(0, CGFloat(d.double(forKey: "livePreviewDistance"))) }
        return t
    }()

    /// 还要等多少秒才该再算（0：现在就算）。startedAt 是上次开始的时刻，moved 是指针离上次算到的位置多远。
    /// 差不到 0.1 ms 算到点：定时器按算出的时刻触发，再减一次可能因为浮点误差还差一点点，不放宽会一直重排。
    func wait(now: CFTimeInterval, startedAt: CFTimeInterval, lastMoveAt: CFTimeInterval, moved: CGFloat) -> Double {
        guard interval > 0 else { return 0 }
        let slack = 0.0001
        let since = now - startedAt
        if since < interval - slack { return interval - since }
        if moved >= distance { return 0 }
        let still = now - lastMoveAt
        if still >= settle - slack || since >= maxGap - slack { return 0 }
        return min(settle - still, maxGap - since)
    }
}
