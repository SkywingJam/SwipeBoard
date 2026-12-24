import CoreGraphics

/// 键盘的层：字母层可以滑动输入，符号层只能点击。
public enum Layer: Equatable {
    case letters
    case symbols
}

public enum KeyAction: Equatable {
    case char(Character)
    case backspace
    case shift
    case toggleLayer
    /// 语言切换键（预留）。外观和行为还没最终定，见 docs/plan.md。
    case globe
    case space
    case enter
}

public struct Key: Equatable {
    public let label: String
    public let action: KeyAction
    /// 以“键宽 = 1”为单位的坐标，原点在键盘区左上角，y 向下。
    public let frame: CGRect

    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    public var isLetter: Bool {
        if case .char(let c) = action { return c.isLetter }
        return false
    }
}

/// 键盘几何。识别器和界面用同一份坐标，保证画出来的键和识别用的键心一致。
public enum KeyboardLayout {
    public static let width: CGFloat = 10
    /// 字母区和底行一共 4 行（y 从 0 到 4）。
    public static let rows: CGFloat = 4
    /// 数字行在字母区上方，y 从 -numberRowHeight 到 0。放在负坐标上，字母键的坐标就和加数字行之前一样，
    /// 以前录下的轨迹不用换算。
    public static let numberRowHeight: CGFloat = 0.8
    /// 整个键盘区的上边（含数字行）。
    public static var top: CGFloat { -numberRowHeight }

    public static func keys(for layer: Layer) -> [Key] {
        switch layer {
        case .letters: return lettersLayer
        case .symbols: return symbolsLayer
        }
    }

    /// a–z 的键心。
    public static let letterCenters: [Character: CGPoint] = {
        var map: [Character: CGPoint] = [:]
        for key in lettersLayer {
            if case .char(let c) = key.action, c.isLetter { map[c] = key.center }
        }
        return map
    }()

    /// 词在键盘上的理想轨迹：字母键心连线，连续重复字母只算一次。
    public static func keyPath(for word: String) -> [CGPoint] {
        var pts: [CGPoint] = []
        var last: Character?
        for c in word where c != last {
            last = c
            if let p = letterCenters[c] { pts.append(p) }
        }
        return pts
    }

    public static func key(at p: CGPoint, layer: Layer) -> Key? {
        let all = keys(for: layer)
        if let hit = all.first(where: { $0.frame.contains(p) }) { return hit }
        // 落在键盘边缘外一点点时，取最近的键。
        guard p.x > -0.5, p.x < width + 0.5, p.y > top - 0.5, p.y < rows + 0.5 else { return nil }
        return all.min(by: { $0.center.distance(to: p) < $1.center.distance(to: p) })
    }

    // MARK: - 各层定义

    private static func row(_ chars: String, y: CGFloat, startX: CGFloat, height: CGFloat = 1) -> [Key] {
        chars.enumerated().map { i, c in
            Key(label: String(c), action: .char(c),
                frame: CGRect(x: startX + CGFloat(i), y: y, width: 1, height: height))
        }
    }

    /// 两层都有的数字行。中文输入时数字也用来选系统候选。
    private static let numberRow = row("1234567890", y: -numberRowHeight, startX: 0, height: numberRowHeight)

    private static func bottomRow(toggleLabel: String) -> [Key] {
        [
            // 左右各 2.5 个键宽，空格居中（语音输入按钮在候选栏右端，2026-11-29 用户选的方案 A）。
            Key(label: toggleLabel, action: .toggleLayer, frame: CGRect(x: 0, y: 3, width: 1.25, height: 1)),
            Key(label: "globe", action: .globe, frame: CGRect(x: 1.25, y: 3, width: 1.25, height: 1)),
            Key(label: "space", action: .space, frame: CGRect(x: 2.5, y: 3, width: 5, height: 1)),
            Key(label: ".", action: .char("."), frame: CGRect(x: 7.5, y: 3, width: 1, height: 1)),
            Key(label: "⏎", action: .enter, frame: CGRect(x: 8.5, y: 3, width: 1.5, height: 1)),
        ]
    }

    private static let lettersLayer: [Key] = {
        var keys: [Key] = numberRow
        keys += row("qwertyuiop", y: 0, startX: 0)
        keys += row("asdfghjkl", y: 1, startX: 0.5)
        keys.append(Key(label: "⇧", action: .shift, frame: CGRect(x: 0, y: 2, width: 1.5, height: 1)))
        keys += row("zxcvbnm", y: 2, startX: 1.5)
        keys.append(Key(label: "⌫", action: .backspace, frame: CGRect(x: 8.5, y: 2, width: 1.5, height: 1)))
        keys += bottomRow(toggleLabel: "123")
        return keys
    }()

    private static let symbolsLayer: [Key] = {
        var keys: [Key] = numberRow
        // 数字已经在数字行里，这一排换成其他符号。
        keys += row("[]{}^*=<>~", y: 0, startX: 0)
        keys += row("-/:;()$&@\"", y: 1, startX: 0)
        keys += row(",?!'_%#", y: 2, startX: 0)
        keys.append(Key(label: "+", action: .char("+"), frame: CGRect(x: 7, y: 2, width: 1, height: 1)))
        keys.append(Key(label: "⌫", action: .backspace, frame: CGRect(x: 8, y: 2, width: 2, height: 1)))
        keys += bottomRow(toggleLabel: "ABC")
        return keys
    }()
}

extension CGPoint {
    public func distance(to o: CGPoint) -> CGFloat {
        let dx = x - o.x, dy = y - o.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
