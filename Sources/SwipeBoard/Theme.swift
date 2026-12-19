import AppKit

/// 键盘的配色和质感。方向见 docs/plan.md“界面风格”，样子见 docs/design/ui-mockups-2026-11-28.html。
/// 跟随系统外观：深色、浅色都用 B（tvOS 焦点）的扁平按键（2026-11-28 用户定：原来 A 的键有顶部亮边和投影，
/// 像老版本 iOS）：键是半透明的平块、没有亮边和投影，按下或光标所在的键整键变成白色（浅色外观是深色）。
struct KeyboardTheme: Equatable {
    let name: String
    /// 毛玻璃用深色还是浅色外观。
    let darkGlass: Bool
    /// 盖在毛玻璃上的底色和内描边。
    let panelTint: NSColor
    let panelBorder: NSColor
    /// 截图（缩放时的快照）里没有毛玻璃，用这个不透明的颜色代替。
    let snapshotFill: NSColor
    /// 不用毛玻璃，底色不透明（高对比）。
    var opaquePanel = false
    var panelBorderWidth: CGFloat = 0.5

    let keyFill: NSColor
    /// 功能键（Shift、退格、123、地球、回车、句号等）。
    let fnFill: NSColor
    let keyText: NSColor
    /// 键顶部内侧的一道细亮边（A 的玻璃质感），没有就是 nil。
    let keyTopHighlight: NSColor?
    /// 键的投影：颜色、向下偏移、模糊半径（pt）。
    let keyShadow: (color: NSColor, dy: CGFloat, blur: CGFloat)
    /// 键的细外框，没有就是 nil。
    let keyOutline: NSColor?
    /// 按下的键：在原来的键上叠一层（不整键重画，见 KeyboardView.drawKey），再描一圈边。
    let pressedOverlay: NSColor
    let pressedRing: NSColor
    /// Shift 开着时 Shift 键的底色和图标颜色。
    let shiftOnFill: NSColor
    let shiftOnText: NSColor

    let pill: NSColor
    let grip: NSColor
    let candidateText: NSColor
    let separator: NSColor
    /// 选中的英文候选的文字颜色（不加底色，和中文的系统候选、拼音候选一样用强调色文字）。
    let selectedText: NSColor
    /// 系统候选、拼音候选里首选 / 选中的强调色。
    let accentText: NSColor
    let systemText: NSColor
    let systemNumber: NSColor
    let subtext: NSColor
    /// 滑动轨迹（彗星尾）的颜色，整条一样、半透明：深色白 0.5、浅色黑 0.36、高对比黄 0.9（照 iOS 录屏估，2026-11-29）。
    let trail: NSColor
    /// 键上文字的粗细；功能键文字颜色（nil 时同 keyText）；键的内描边（高对比）。
    var labelWeight: NSFont.Weight = .regular
    var fnText: NSColor? = nil
    var keyBorder: NSColor? = nil
    var fnBorder: NSColor? = nil
    /// 按下时整键换成这个底色和文字色（不透明的键可以整键盖住）；nil 时用 pressedOverlay 叠一层。
    var pressedSolid: (fill: NSColor, text: NSColor)? = nil
    /// 大屏模式：光标所在键浮起（B 的 tvOS 焦点效果）的底色和文字色。
    var liftFill: NSColor = .white
    var liftText = NSColor(white: 0.07, alpha: 1)
    /// 大屏模式：点键时弹出的放大字母（类似 iOS）的底色和文字色。
    /// 不透明（盖住下面那排键的字），比按键亮一档；细边让它从键上浮出来。
    /// 真实窗口里毛玻璃底约 24、按键约 39（2026-11-28 实测，截图原始值），弹出框取 56 左右；
    /// 原来的 79 比按键亮一倍，显得发白（离屏截图的底是不透明近似色，比真实毛玻璃亮，看不出来）。
    var popupFill = NSColor(srgbRed: 56 / 255, green: 57 / 255, blue: 62 / 255, alpha: 1)
    var popupText: NSColor = .white
    var popupBorder: NSColor? = NSColor(white: 1, alpha: 0.12)
    /// 大屏模式：实时首选气泡。
    var bubbleFill = NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1)
    var bubbleText: NSColor = .white

    static func == (a: Self, b: Self) -> Bool { a.name == b.name }

    private static let macDarkBase = KeyboardTheme(
        name: "B 深色", darkGlass: true,
        panelTint: NSColor(srgbRed: 20 / 255, green: 20 / 255, blue: 24 / 255, alpha: 0.72),
        panelBorder: NSColor(white: 1, alpha: 0.1),
        snapshotFill: NSColor(srgbRed: 26 / 255, green: 26 / 255, blue: 30 / 255, alpha: 0.97),
        keyFill: NSColor(white: 1, alpha: 0.08), fnFill: NSColor(white: 1, alpha: 0.05), keyText: NSColor(white: 1, alpha: 0.92),
        keyTopHighlight: nil, keyShadow: (.clear, 0, 0), keyOutline: nil,
        pressedOverlay: NSColor(white: 1, alpha: 0.15), pressedRing: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1),
        shiftOnFill: NSColor(white: 0.92, alpha: 1), shiftOnText: NSColor(white: 0.1, alpha: 1),
        pill: NSColor(white: 1, alpha: 0.28), grip: NSColor(white: 1, alpha: 0.5),
        candidateText: NSColor(white: 1, alpha: 0.85), separator: NSColor(white: 1, alpha: 0.15),
        selectedText: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1),
        accentText: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1),
        systemText: NSColor(white: 1, alpha: 0.9), systemNumber: NSColor(white: 1, alpha: 0.45),
        subtext: NSColor(white: 1, alpha: 0.55),
        trail: NSColor(white: 1, alpha: 0.5))

    static let macDark: KeyboardTheme = {
        var t = macDarkBase
        t.labelWeight = .medium
        t.fnText = NSColor(white: 1, alpha: 0.7)
        t.pressedSolid = (.white, NSColor(white: 0.07, alpha: 1))
        return t
    }()

    static let macLight: KeyboardTheme = {
        var t = macLightBase
        t.labelWeight = .medium
        t.pressedSolid = (NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1), .white)
        t.popupFill = .white
        t.popupText = NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1)
        t.popupBorder = NSColor(white: 0, alpha: 0.08)
        return t
    }()

    private static let macLightBase = KeyboardTheme(
        name: "B 浅色", darkGlass: false,
        panelTint: NSColor(srgbRed: 236 / 255, green: 236 / 255, blue: 240 / 255, alpha: 0.72),
        panelBorder: NSColor(white: 0, alpha: 0.12),
        snapshotFill: NSColor(srgbRed: 232 / 255, green: 232 / 255, blue: 236 / 255, alpha: 0.97),
        keyFill: .white, fnFill: NSColor(srgbRed: 211 / 255, green: 212 / 255, blue: 218 / 255, alpha: 1),
        keyText: NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1),
        keyTopHighlight: nil, keyShadow: (.clear, 0, 0), keyOutline: NSColor(white: 0, alpha: 0.06),
        pressedOverlay: NSColor(white: 0, alpha: 0.04), pressedRing: NSColor(srgbRed: 0, green: 122 / 255, blue: 1, alpha: 1),
        shiftOnFill: NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1), shiftOnText: .white,
        pill: NSColor(white: 0, alpha: 0.2), grip: NSColor(white: 0, alpha: 0.5),
        candidateText: NSColor(srgbRed: 58 / 255, green: 58 / 255, blue: 60 / 255, alpha: 1), separator: NSColor(white: 0, alpha: 0.12),
        selectedText: NSColor(srgbRed: 0, green: 122 / 255, blue: 1, alpha: 1),
        accentText: NSColor(srgbRed: 0, green: 122 / 255, blue: 1, alpha: 1),
        systemText: NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1), systemNumber: NSColor(white: 0, alpha: 0.4),
        subtext: NSColor(white: 0, alpha: 0.5),
        trail: NSColor(white: 0, alpha: 0.36))

    /// C. 高对比（大屏模式里的选项）：纯黑底、描边键、粗体字、黄色强调，远看最清楚。不跟随系统外观。
    static let highContrast: KeyboardTheme = {
        let yellow = NSColor(srgbRed: 1, green: 214 / 255, blue: 10 / 255, alpha: 1)
        var t = KeyboardTheme(
            name: "C 高对比", darkGlass: true,
            panelTint: .black, panelBorder: NSColor(white: 0.2, alpha: 1), snapshotFill: .black,
            keyFill: .black, fnFill: .black, keyText: .white,
            keyTopHighlight: nil, keyShadow: (.clear, 0, 0), keyOutline: nil,
            pressedOverlay: .clear, pressedRing: yellow,
            shiftOnFill: .white, shiftOnText: .black,
            pill: NSColor(white: 0.4, alpha: 1), grip: NSColor(white: 0.6, alpha: 1),
            candidateText: .white, separator: NSColor(white: 0.33, alpha: 1),
            selectedText: yellow, accentText: yellow,
            systemText: .white, systemNumber: NSColor(white: 1, alpha: 0.8), subtext: NSColor(white: 0.73, alpha: 1),
            trail: yellow.withAlphaComponent(0.9))
        t.opaquePanel = true
        t.panelBorderWidth = 2
        t.labelWeight = .bold
        t.fnText = NSColor(white: 0.78, alpha: 1)
        t.keyBorder = NSColor(white: 0.42, alpha: 1)
        t.fnBorder = NSColor(white: 0.27, alpha: 1)
        t.pressedSolid = (yellow, .black)
        t.liftFill = yellow
        t.liftText = .black
        t.popupFill = yellow
        t.popupText = .black
        t.popupBorder = nil
        t.bubbleFill = yellow
        t.bubbleText = .black
        return t
    }()

    /// 按外观选主题（深色 → A，浅色 → D）；大屏模式打开了高对比时用 C。
    static func forAppearance(_ a: NSAppearance, highContrast: Bool = false) -> KeyboardTheme {
        if highContrast { return .highContrast }
        return a.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? .macLight : .macDark
    }
}

/// 大屏模式（为电视做的界面改动，见 docs/plan.md“大屏模式”）。菜单里开关，默认关；打开后里面各项按默认值。
struct BigScreenOptions: Equatable {
    var enabled = false
    /// 光标所在键浮起。
    var focus = true
    /// 滑动时在指针上方显示实时首选。
    var liveTop = true
    var spaceHint = false
    /// 点键时弹出放大的字母。
    var popup = true
    /// 高对比风格（C）。
    var highContrast = false
    /// 字号：按键文字、候选栏、实时首选的放大倍数。
    var fontScale = 1.15
    static var fontScales: [(String, Double)] {
        [(tr("标准", "Standard"), 1.0), (tr("大（默认）", "Large (default)"), 1.15), (tr("特大", "Extra large"), 1.3)]
    }
    /// 实际用的字号倍数（大屏模式关着时是 1）。
    var effectiveFontScale: CGFloat { enabled ? CGFloat(fontScale) : 1 }

    var focusOn: Bool { enabled && focus }
    var liveTopOn: Bool { enabled && liveTop }
    var popupOn: Bool { enabled && popup }
    var highContrastOn: Bool { enabled && highContrast }

    private static let keys = (enabled: "bigScreen", focus: "bigScreenFocus", liveTop: "bigScreenLiveTop", highContrast: "bigScreenHighContrast",
                               fontScale: "bigScreenFontScale", popup: "bigScreenPopup", spaceHint: "bigScreenSpaceHint")

    static func load() -> BigScreenOptions {
        let d = UserDefaults.standard
        var o = BigScreenOptions()
        o.enabled = d.bool(forKey: keys.enabled)
        if d.object(forKey: keys.focus) != nil { o.focus = d.bool(forKey: keys.focus) }
        if d.object(forKey: keys.liveTop) != nil { o.liveTop = d.bool(forKey: keys.liveTop) }
        o.spaceHint = d.bool(forKey: keys.spaceHint)
        o.highContrast = d.bool(forKey: keys.highContrast)
        if d.object(forKey: keys.popup) != nil { o.popup = d.bool(forKey: keys.popup) }
        if d.object(forKey: keys.fontScale) != nil { o.fontScale = d.double(forKey: keys.fontScale) }
        return o
    }

    func save() {
        let d = UserDefaults.standard
        d.set(enabled, forKey: Self.keys.enabled)
        d.set(focus, forKey: Self.keys.focus)
        d.set(liveTop, forKey: Self.keys.liveTop)
        d.set(spaceHint, forKey: Self.keys.spaceHint)
        d.set(highContrast, forKey: Self.keys.highContrast)
        d.set(fontScale, forKey: Self.keys.fontScale)
        d.set(popup, forKey: Self.keys.popup)
    }
}

/// 不接收鼠标的毛玻璃（铺在键盘最底下）。
final class GlassView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
