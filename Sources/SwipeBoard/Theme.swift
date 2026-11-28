import AppKit

/// 键盘的配色和质感。方向见 docs/plan.md“界面风格”，样子见 docs/design/ui-mockups-2026-11-28.html 的 A、D。
/// 跟随系统外观：深色用 A（macOS 深色毛玻璃），浅色用 D（macOS 浅色）。
struct KeyboardTheme: Equatable {
    let name: String
    /// 毛玻璃用深色还是浅色外观。
    let darkGlass: Bool
    /// 盖在毛玻璃上的底色和内描边。
    let panelTint: NSColor
    let panelBorder: NSColor
    /// 截图（缩放时的快照）里没有毛玻璃，用这个不透明的颜色代替。
    let snapshotFill: NSColor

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
    /// 选中的候选：文字颜色；有底色时文字放在一个圆角底色上（A）。
    let selectedText: NSColor
    let selectedPill: NSColor?
    /// 选中的候选没有底色时（拼音候选、系统候选）用的强调色。
    let accentText: NSColor
    let systemText: NSColor
    let systemNumber: NSColor
    let subtext: NSColor
    let trail: NSColor

    static func == (a: Self, b: Self) -> Bool { a.name == b.name }

    static let macDark = KeyboardTheme(
        name: "A 深色", darkGlass: true,
        panelTint: NSColor(srgbRed: 28 / 255, green: 28 / 255, blue: 32 / 255, alpha: 0.58),
        panelBorder: NSColor(white: 1, alpha: 0.18),
        snapshotFill: NSColor(srgbRed: 30 / 255, green: 30 / 255, blue: 34 / 255, alpha: 0.96),
        keyFill: NSColor(white: 1, alpha: 0.13), fnFill: NSColor(white: 1, alpha: 0.07), keyText: .white,
        keyTopHighlight: NSColor(white: 1, alpha: 0.18), keyShadow: (NSColor(white: 0, alpha: 0.25), 1, 2), keyOutline: nil,
        pressedOverlay: NSColor(white: 1, alpha: 0.15), pressedRing: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.9),
        shiftOnFill: NSColor(white: 0.92, alpha: 1), shiftOnText: NSColor(white: 0.1, alpha: 1),
        pill: NSColor(white: 1, alpha: 0.28), grip: NSColor(white: 1, alpha: 0.5),
        candidateText: NSColor(white: 1, alpha: 0.85), separator: NSColor(white: 1, alpha: 0.15),
        selectedText: .white, selectedPill: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.9),
        accentText: NSColor(srgbRed: 100 / 255, green: 181 / 255, blue: 1, alpha: 1),
        systemText: NSColor(white: 1, alpha: 0.9), systemNumber: NSColor(white: 1, alpha: 0.45),
        subtext: NSColor(white: 1, alpha: 0.55),
        trail: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.85))

    static let macLight = KeyboardTheme(
        name: "D 浅色", darkGlass: false,
        panelTint: NSColor(srgbRed: 236 / 255, green: 236 / 255, blue: 240 / 255, alpha: 0.72),
        panelBorder: NSColor(white: 0, alpha: 0.12),
        snapshotFill: NSColor(srgbRed: 232 / 255, green: 232 / 255, blue: 236 / 255, alpha: 0.97),
        keyFill: .white, fnFill: NSColor(srgbRed: 211 / 255, green: 212 / 255, blue: 218 / 255, alpha: 1),
        keyText: NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1),
        keyTopHighlight: nil, keyShadow: (NSColor(white: 0, alpha: 0.18), 1, 0), keyOutline: NSColor(white: 0, alpha: 0.06),
        pressedOverlay: NSColor(white: 0, alpha: 0.04), pressedRing: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 1),
        shiftOnFill: NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1), shiftOnText: .white,
        pill: NSColor(white: 0, alpha: 0.2), grip: NSColor(white: 0, alpha: 0.5),
        candidateText: NSColor(srgbRed: 58 / 255, green: 58 / 255, blue: 60 / 255, alpha: 1), separator: NSColor(white: 0, alpha: 0.12),
        selectedText: NSColor(srgbRed: 10 / 255, green: 111 / 255, blue: 214 / 255, alpha: 1), selectedPill: nil,
        accentText: NSColor(srgbRed: 10 / 255, green: 111 / 255, blue: 214 / 255, alpha: 1),
        systemText: NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1), systemNumber: NSColor(white: 0, alpha: 0.4),
        subtext: NSColor(white: 0, alpha: 0.5),
        trail: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 1, alpha: 0.7))

    /// 按外观选主题（深色 → A，浅色 → D）。
    static func forAppearance(_ a: NSAppearance) -> KeyboardTheme {
        a.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? .macLight : .macDark
    }
}

/// 不接收鼠标的毛玻璃（铺在键盘最底下）。
final class GlassView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
