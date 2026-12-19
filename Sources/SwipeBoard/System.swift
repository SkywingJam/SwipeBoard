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

    func redo() {
        post(keyCode: CGKeyCode(kVK_ANSI_Z), flags: [.maskCommand, .maskShift])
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

    static var pinyinActive: Bool {
        sourceID(TISCopyCurrentKeyboardInputSource().takeRetainedValue()) == pinyinID && !IsSecureEventInputEnabled()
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
    /// 键盘视图。放在一个透明容器里（容器是窗口的 contentView），拖动缩放时窗口先放大，只改键盘在容器里的大小。
    let keyboardView: KeyboardView

    init(view: KeyboardView) {
        keyboardView = view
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
        let container = NSView()
        container.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        contentView = container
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

        /// 普通模式和大屏模式各记一份位置和大小（大屏模式默认大一些）。
        static var bigScreen = false
        static var defaultsKey: String { bigScreen ? "panelPlacementBig" : "panelPlacement" }
        static let minWidthPoints: CGFloat = 360
        /// 菜单里的大小预设（占屏幕宽度的比例）。
        static let presets: [Double] = [0.25, 0.3, 0.35, 0.4, 0.5, 0.62, 0.8]
        /// 默认大小：普通模式 35%（桌面显示器上约 670 pt），大屏模式 62%（电视）。
        static var standard: Placement {
            var p = Placement()
            p.width = bigScreen ? 0.62 : 0.35
            return p
        }

        static func load() -> Placement {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let p = try? JSONDecoder().decode(Placement.self, from: data) else { return standard }
            return p
        }

        func save() {
            if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
        }
    }

    private(set) var placement = Placement.load()

    /// 进出大屏模式：换成那个模式记下的位置和大小。
    func switchPlacement(bigScreen: Bool) {
        guard Placement.bigScreen != bigScreen else { return }
        Placement.bigScreen = bigScreen
        placement = Placement.load()
        if isVisible { placeOnCurrentScreen() }
        onPlacementChange?()
    }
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

    /// 跟着输入框：键盘放在光标（没有光标时是输入框）旁边，优先放在下面，下面放不下放上面，不盖住它；
    /// 横向对准输入框中间。大小按保存的比例，这次的位置不保存。读不到合适的位置时放回平常的位置。
    func placeNear(_ focus: FocusReader.Focus) {
        let ref = focus.caret ?? focus.field
        let screen = ref.flatMap { r in NSScreen.screens.first { $0.frame.contains(CGPoint(x: r.midX, y: r.midY)) } } ?? self.screen ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        let home = Self.frame(for: placement, in: vf)
        guard let t = focus.target(in: vf) else { setFrame(home, display: true); return }
        let size = home.size
        // 放在下方时多空出系统拼音候选框的位置：候选框出现在输入框正下方、约 30 pt 高，窗口层级比键盘高，
        // 只空 16 pt 的话会盖住键盘最上面一条（2026-11-28 用户录屏，Helium 地址栏）。放在上方时候选框在另一边。
        let gapBelow: CGFloat = 44, gapAbove: CGFloat = 16
        let centerX = focus.field.map { $0.width <= vf.width ? $0.midX : t.midX } ?? t.midX
        let x = min(max(centerX - size.width / 2, vf.minX), vf.maxX - size.width)
        let below = t.minY - gapBelow - size.height, above = t.maxY + gapAbove
        let y: CGFloat
        if below >= vf.minY { y = below }
        else if above + size.height <= vf.maxY { y = above }
        else { y = t.minY - vf.minY > vf.maxY - t.maxY ? vf.minY : vf.maxY - size.height }   // 两边都放不下：贴着空间大的一边
        setFrame(CGRect(x: x, y: y, width: size.width, height: size.height).integral, display: true)
    }

    func setPlacement(_ p: Placement) {
        placement = p
        savePlacement(placement)
        placeOnCurrentScreen()
        onPlacementChange?()
    }

    /// 位置、大小变了（拖动、缩放、选预设、换模式）：设置窗口用它刷新。
    var onPlacementChange: (() -> Void)?

    static func frame(for p: Placement, in vf: CGRect) -> CGRect {
        // 宽度还要受可用高度限制（超宽屏上选大预设时，按宽度算出的高度可能超过屏幕，底行会被裁掉）。
        let maxW = min(vf.width, vf.height / KeyboardView.height(forWidth: 1))
        let w = min(max(CGFloat(p.width) * vf.width, Placement.minWidthPoints), maxW).rounded(.down)
        let h = KeyboardView.height(forWidth: w).rounded()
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
    /// 收起成贴边小图标时调用。参数是边、当时键盘的高度（中心 y）和判断收起时用的屏幕
    /// （窗口恢复到拖动前的位置之前取的：跨屏甩出时，窗口恢复后可能回到起始屏）。
    var onDock: ((Edge, CGFloat, NSScreen?) -> Void)?

    /// 测试用的接口（--check-logic）：开始系统拖动（默认 performDrag）、读鼠标左键是否按着、保存位置。
    var startSystemDrag: ((NSEvent) -> Void)?
    var isMouseDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    var savePlacement: (Placement) -> Void = { $0.save() }

    /// 移动时最近的光标轨迹（保留 Fling.trackSpan 秒），用来判断是不是“甩出去”。规则见 SwipeCore 的 Fling。
    private var recent: [Fling.Sample] = []
    /// 最近一次甩出去判断的说明（写进 SWIPEBOARD_DRAGLOG 调试日志）。
    private var lastFlingNote = ""
    /// 这次拖动是否按“三指拖移”判断（开始拖动时读系统设置）。
    private var threeFingerDrag = false
    /// 调试：探针强制按三指拖移开 / 关判断（nil 表示读系统设置）。
    var threeFingerDragOverride: Bool?
    /// 三指拖移开时，鼠标停下 Fling.settle 秒后的判断。
    private var flingCheck: DispatchWorkItem?
    /// 第几次移动。松手轮询、排队的甩出判断都带着开始时的代数，对不上（拖动已取消或开始了新的一次）就什么都不做。
    private(set) var dragGeneration = 0
    /// 这次拖动收到的拖动事件的 subtype（写进 SWIPEBOARD_DRAGLOG，看鼠标和三指拖移能不能分开，见 Fling）。
    private var dragSubtypes: [String: Int] = [:]

    func dragBegin(resize: Bool, at mouse: CGPoint) {
        drag = (resize, mouse, frame)
        recent = [Fling.Sample(mouse, ProcessInfo.processInfo.systemUptime)]
        lastFlingNote = ""
        flingCheck?.cancel()
        if resize { beginLiveResize() }
    }

    // MARK: - 拖动缩放

    /// 拖动缩放时键盘的目标位置和大小（屏幕坐标）。nil 表示没在缩放。
    private var liveResizeFrame: CGRect?
    /// 拖动缩放时显示的键盘快照。
    private var resizeSnapshot: CALayer?

    /// 每一步都改窗口尺寸、重画键盘的话，每步要 10 ms 以上（2026-11-28 测：系统每次给窗口换一块新尺寸的画布，
    /// 4K 下还要整块重画约 47 ms）。所以开始缩放时：给键盘拍一张快照，窗口一次放大到整个可用区域（透明的，
    /// 看不出来），键盘视图隐身（仍接收鼠标事件），拖动时只改快照图层的大小（显卡缩放图片）。
    /// 松手时窗口一次设成最终大小，键盘按新尺寸重画。
    private func beginLiveResize() {
        guard let vf = screen?.visibleFrame, let container = contentView, let rootLayer = container.layer,
              let rep = keyboardView.snapshot() else { return }
        let f = frame
        liveResizeFrame = f
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let snap = CALayer()
        snap.contents = rep.cgImage
        snap.contentsGravity = .resize
        snap.contentsScale = backingScaleFactor
        hasShadow = false
        keyboardView.autoresizingMask = []
        keyboardView.alphaValue = 0
        setFrame(vf, display: false)
        keyboardView.frame = f.offsetBy(dx: -vf.minX, dy: -vf.minY)
        snap.frame = keyboardView.frame
        rootLayer.addSublayer(snap)
        CATransaction.commit()
        resizeSnapshot = snap
    }

    private func endLiveResize() {
        guard let f = liveResizeFrame else { return }
        liveResizeFrame = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resizeSnapshot?.removeFromSuperlayer()
        resizeSnapshot = nil
        setFrame(f.integral, display: false)
        keyboardView.frame = contentView?.bounds ?? CGRect(origin: .zero, size: f.size)
        keyboardView.autoresizingMask = [.width, .height]
        keyboardView.alphaValue = 1
        hasShadow = true
        CATransaction.commit()
        invalidateShadow()
    }

    /// 缩放：底边和中心不动，向右或向上拖变大，长宽比例不变。（移动由系统拖动，见 nativeMove。）
    func dragUpdate(to mouse: CGPoint, time: TimeInterval) {
        guard let d = drag, d.resize, liveResizeFrame != nil, let vf = screen?.visibleFrame else { return }
        // 左下角固定，右上角跟着鼠标：宽高比固定，把鼠标位移投影到对角线方向上，
        // 沿对角线拖时右上角正好在鼠标下（原来是中心固定，宽度变化约是鼠标位移的 2 倍）。
        let dx = mouse.x - d.mouse.x, dy = mouse.y - d.mouse.y
        let W = d.frame.width, H = d.frame.height
        let t = (dx * W + dy * H) / (W * W + H * H)
        // 碰到屏幕右边、上边就不再变大（不挪动键盘，免得手柄和鼠标错开）。
        let aspect = KeyboardView.height(forWidth: 1)  // 键盘固定的高宽比（不用窗口现在的，它可能被取整过）
        let maxW = min(vf.maxX - d.frame.minX, (vf.maxY - d.frame.minY) / aspect, vf.width)
        let w = min(max(W * (1 + t), Placement.minWidthPoints), maxW)
        let f = CGRect(x: d.frame.minX, y: d.frame.minY, width: w, height: KeyboardView.height(forWidth: w)).integral
        liveResizeFrame = f
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resizeSnapshot?.frame = f.offsetBy(dx: -frame.minX, dy: -frame.minY)
        CATransaction.commit()
    }

    /// 是不是甩出去（规则见 Fling.judge）：released 表示松手时判断，否则是三指拖移下停下 Fling.settle 秒时判断。
    /// 是的话返回方向。
    private func flingEdge(now: TimeInterval, released: Bool) -> Edge? {
        guard let d = drag, !d.resize, let vf = screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return nil }
        let verdict = Fling.judge(track: recent, startMouse: d.mouse, startFrame: d.frame, screen: vf,
                                  now: now, released: released, threeFingerDrag: threeFingerDrag)
        lastFlingNote = verdict.note
        dragLog.append(verdict.note)
        switch verdict.edge {
        case .left?: return .left
        case .right?: return .right
        case nil: return nil
        }
    }

    private func checkFling(now: TimeInterval) {
        if let edge = flingEdge(now: now, released: false) { dragLog.append("甩出去，收起"); dockNow(edge) }
    }

    /// 收起：位置回到拖动前（展开时用），不保存这次拖动；之后的拖动事件和松手都忽略。
    /// 判断时用的屏幕在恢复位置之前取下来交给 onDock（跨屏甩出时，恢复后窗口回到起始屏）。
    private func dockNow(_ edge: Edge) {
        guard let start = drag?.frame else { return }
        flingCheck?.cancel()
        drag = nil
        let y = frame.midY
        let judgedScreen = screen ?? NSScreen.main
        setFrame(start, display: false)
        onDock?(edge, y, judgedScreen)
    }

    /// 移动中收起键盘（快捷键、全屏自动收起）：放弃这次移动。清掉拖动状态、松手轮询、移动监听和排队的甩出判断，
    /// 代数加一，这一轮已经排上的回调都不再起作用：不保存位置、不收起成小图标、不调 nativeMove 的 done。
    /// 位置不保存，下次显示时按保存的位置摆（placeOnCurrentScreen）。缩放不走这里（收起时和松手一样收尾）。
    func cancelMove() {
        dragGeneration += 1
        flingCheck?.cancel()
        flingCheck = nil
        let wasMoving = nativeMoving
        finishNativeMove()
        if drag?.resize == false { drag = nil }
        recent = []
        if wasMoving { dragLog.append("收起键盘，取消这次移动 \(ProcessInfo.processInfo.systemUptime)"); flushDragLog() }
    }

    /// 测试用：是不是还留着移动的状态（拖动、松手轮询、移动监听、排队的甩出判断）。
    var moveStateForCheck: [String] {
        var left: [String] = []
        if drag != nil { left.append("拖动状态") }
        if nativeMoving { left.append("系统拖动标记") }
        if releaseTimer != nil { left.append("松手轮询") }
        if moveObserver != nil { left.append("移动监听") }
        if let f = flingCheck, !f.isCancelled { left.append("甩出判断") }
        return left
    }

    // MARK: - 系统拖动（移动）

    /// 正在由系统拖动窗口。
    private var nativeMoving = false
    /// 调试：环境变量 SWIPEBOARD_DRAGLOG 指定文件时，记下系统拖动过程中收到的通知。
    private var dragLog: [String] = []

    private var moveObserver: NSObjectProtocol?
    private var releaseTimer: Timer?

    /// 移动键盘：交给系统拖动窗口（和拖普通窗口的标题栏一样跟手，不会落后光标一拍）。
    /// performDrag 调用后马上返回，系统在后台拖；我们监听窗口移动，检查是不是拖出了屏幕边缘、是不是甩出去，
    /// 并每 30 毫秒看一次鼠标松开没有（系统拖动时本视图收不到 mouseUp）。松开后调用 done。
    func nativeMove(with event: NSEvent, done: @escaping () -> Void) {
        finishNativeMove()
        dragGeneration += 1
        let gen = dragGeneration
        dragBegin(resize: false, at: NSEvent.mouseLocation)
        nativeMoving = true
        dragSubtypes = [:]
        // 三指拖移设置只读不写；读不到按没开处理。
        let three = Fling.readThreeFingerDrag()
        threeFingerDrag = threeFingerDragOverride ?? three.on
        dragLog = ["开始 \(ProcessInfo.processInfo.systemUptime)",
                   "三指拖移：\(three.raw)，按\(threeFingerDrag ? "开" : "关")判断\(threeFingerDragOverride == nil ? "" : "（探针强制）")"]
        moveObserver = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: .main) { [weak self] _ in
            self?.nativeMoved()
        }
        if let start = startSystemDrag { start(event) } else { performDrag(with: event) }
        releaseTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self, gen == self.dragGeneration, !self.isMouseDown() else { return }
            self.dragLog.append("松开 \(ProcessInfo.processInfo.systemUptime)")
            self.finishNativeMove()
            self.dragLog.append("轨迹 \(self.recent.map { "(\(Int($0.p.x)),\(Int($0.p.y)) @\(String(format: "%.3f", $0.t)))" })")
            self.dragLog.append("拖动事件 subtype \(self.dragSubtypes.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))")
            if self.drag != nil { self.dragEnd(at: NSEvent.mouseLocation, time: ProcessInfo.processInfo.systemUptime) }
            self.dragLog.append("结束时判断 \(self.lastFlingNote)")
            self.flushDragLog()
            done()
        }
    }

    /// 调试：把这次拖动的日志追加到 SWIPEBOARD_DRAGLOG 指定的文件（一次运行里的每次拖动都留下来，探针连续拖好几次）。
    private func flushDragLog() {
        defer { dragLog = [] }
        guard let path = ProcessInfo.processInfo.environment["SWIPEBOARD_DRAGLOG"] else { return }
        let text = dragLog.joined(separator: "\n") + "\n\n"
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// 系统拖动时不把窗口限制在屏幕内：要能拖出左右边缘才能触发收起，否则窗口会在边缘来回跳。
    /// 松手后由 dragEnd 挪回屏幕内。
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        nativeMoving ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    private func finishNativeMove() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        if let o = moveObserver { NotificationCenter.default.removeObserver(o) }
        moveObserver = nil
        nativeMoving = false
    }

    /// 系统拖动中窗口移动的通知（约每 100 毫秒一次，太稀，只用来兜底检查边缘）。
    private func nativeMoved() {
        guard nativeMoving, drag != nil else { return }
        dragLog.append("窗口移动 \(ProcessInfo.processInfo.systemUptime) \(Int(frame.minX)),\(Int(frame.minY))")
        checkEdge(frame)
    }

    /// 系统拖动中收到的每个鼠标拖动事件（约 60 Hz）：记下光标轨迹，按光标推算窗口位置检查边缘。
    /// 没开三指拖移时，甩出去只在松手时判断（dragEnd），拖动中停下不会收起；
    /// 开了三指拖移时，松手信号要晚近 1 秒，所以停下 Fling.settle 秒后就判断。
    /// subtype 是事件的 NSEvent.subtype 和 CGEvent 的 mouseEventSubtype（只记进日志，不参与判断）。
    func nativeTrack(time: TimeInterval, mouse: CGPoint = NSEvent.mouseLocation, subtype: String? = nil) {
        guard nativeMoving, let d = drag else { return }
        if let subtype { dragSubtypes[subtype, default: 0] += 1 }
        recent.append(Fling.Sample(mouse, time))
        if let i = recent.firstIndex(where: { time - $0.t <= Fling.trackSpan }), i > 0 { recent.removeFirst(i) }
        if recent.count > 240 { recent.removeFirst(recent.count - 240) }
        if checkEdge(d.frame.offsetBy(dx: mouse.x - d.mouse.x, dy: mouse.y - d.mouse.y)) { return }
        flingCheck?.cancel()
        guard threeFingerDrag else { return }
        let gen = dragGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, gen == self.dragGeneration else { return }
            self.checkFling(now: time + Fling.settle)
        }
        flingCheck = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Fling.settle, execute: item)
    }

    /// 窗口超出屏幕左右边缘自身宽度的 1/4 就收起。返回是否收起了。
    @discardableResult
    private func checkEdge(_ f: CGRect) -> Bool {
        guard let vf = screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return false }
        if f.minX < vf.minX - f.width / 4 { dragLog.append("拖出左边缘，收起"); dockNow(.left); return true }
        if f.maxX > vf.maxX + f.width / 4 { dragLog.append("拖出右边缘，收起"); dockNow(.right); return true }
        return false
    }

    func dragEnd(at mouse: CGPoint, time: TimeInterval) {
        flingCheck?.cancel()
        endLiveResize()
        guard let d = drag else { return }   // 已经收起了
        if !d.resize, let edge = flingEdge(now: time, released: true) {
            dockNow(edge)
            return
        }
        drag = nil
        guard let vf = screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        // 系统拖动可能把键盘拖到屏幕外一部分（没到收起的程度）：挪回屏幕内。
        var f = frame
        f.origin.x = min(max(f.origin.x, vf.minX), vf.maxX - f.width)
        f.origin.y = min(max(f.origin.y, vf.minY), vf.maxY - f.height)
        if f != frame { setFrame(f, display: true) }
        placement = Self.placement(for: frame, in: vf)
        savePlacement(placement)
        onPlacementChange?()
    }
}
