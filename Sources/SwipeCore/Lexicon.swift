import Foundation
import CoreGraphics

public enum Lexicon {
    public enum ResourceError: Error, CustomStringConvertible {
        case missing(String)
        case corrupt(String, Error)

        public var description: String {
            switch self {
            case .missing(let name): return "找不到词表 \(name)"
            case .corrupt(let name, let error): return "无法读取词表 \(name)：\(error)"
            }
        }
    }

    /// 读“单词<TAB>计数[<TAB>提示]”格式的词表。
    public static func load(from url: URL) throws -> [(String, Double)] {
        try loadEntries(from: url).map { ($0.word, $0.count) }
    }

    /// 带提示列的版本。拼音词表的提示是对应的常用汉字词，显示在候选栏里帮助辨认。
    public static func loadEntries(from url: URL) throws -> [(word: String, count: Double, hint: String?)] {
        let text = try String(contentsOf: url, encoding: .utf8)
        var out: [(word: String, count: Double, hint: String?)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count >= 2, let count = Double(parts[1]) else { continue }
            out.append((String(parts[0]), count, parts.count > 2 ? String(parts[2]) : nil))
        }
        return out
    }

    /// 读“词1 词2<TAB>次数”格式的二元组表。
    public static func loadBigrams(from url: URL) throws -> [(String, String, Double)] {
        let text = try String(contentsOf: url, encoding: .utf8)
        var out: [(String, String, Double)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count == 2, let c = Double(parts[1]) else { continue }
            let words = parts[0].split(separator: " ")
            guard words.count == 2 else { continue }
            out.append((String(words[0]), String(words[1]), c))
        }
        return out
    }

    /// 打包用的严格读法：上面两个读文本时会跳过、或当成正常数读进来的行（列数不对、次数是 nan、inf、0、负数，
    /// 重复的词对），在这里直接报错。打包后的核对用的是同一份读出来的数据，发现不了这些。
    package static func strictEntries(_ text: String) throws -> [(word: String, count: Double, hint: String?)] {
        let rows = try text.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t")
            guard (2...3).contains(parts.count), let count = strictCount(parts[1]) else { throw PackedFailure.badLine(String(line)) }
            return (word: String(parts[0]), count: count, hint: parts.count > 2 ? String(parts[2]) : nil)
        }
        guard !rows.isEmpty, rows.reduce(0, { $0 + $1.count }).isFinite else { throw PackedFailure.badLine("没有词，或次数的总和太大") }
        return rows
    }

    package static func strictBigrams(_ text: String) throws -> [(String, String, Double)] {
        var seen = Set<[Substring]>()
        return try text.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t")
            let words = parts.first?.split(separator: " ") ?? []
            guard parts.count == 2, words.count == 2, let count = strictCount(parts[1]), seen.insert(words).inserted else {
                throw PackedFailure.badLine(String(line))
            }
            return (String(words[0]), String(words[1]), count)
        }
    }

    /// 只收大于 0 的有限十进制数。Double 还认 nan、inf 和十六进制。
    private static func strictCount(_ s: Substring) -> Double? {
        guard s.utf8.allSatisfy({ (48...57).contains($0) || ".eE+-".utf8.contains($0) }),
              let count = Double(s), count > 0, count.isFinite else { return nil }
        return count
    }

    /// 建解码器（不带二元组）。先映射包内的 .bin，坏了或没有时依次试包内和源码仓库的 .txt（开发时直接运行可执行文件）。
    public static func loadDecoder(named name: String) throws -> PathDecoder {
        try loadDecoder(named: name, resourceDirectory: Bundle.main.resourceURL, sourceDirectory: developmentSourceDirectory)
    }

    package static func loadDecoder(named name: String, resourceDirectory: URL?, sourceDirectory: URL?) throws -> PathDecoder {
        let joiner = name == "words-en" ? " " : ""
        return try loadResource(name, resourceDirectory: resourceDirectory, sourceDirectory: sourceDirectory) { url in
            let d = url.pathExtension == "bin"
                ? try PathDecoder(image: FlatImage(contentsOf: url, kind: .lexicon), joiner: joiner)
                : PathDecoder(entries: try loadEntries(from: url), joiner: joiner)
            return d.unitCount > 0 ? d : nil
        }
    }

    /// 把二元组装进解码器。找来源、坏了换下一个、空文件算坏，都和 loadDecoder 一样；
    /// .bin 只认打包时的那份词表，对不上算坏。
    public static func installBigrams(named name: String, into decoder: PathDecoder) throws {
        try installBigrams(named: name, into: decoder, resourceDirectory: Bundle.main.resourceURL, sourceDirectory: developmentSourceDirectory)
    }

    package static func installBigrams(named name: String, into decoder: PathDecoder, resourceDirectory: URL?, sourceDirectory: URL?) throws {
        try loadResource(name, resourceDirectory: resourceDirectory, sourceDirectory: sourceDirectory) { url -> Void? in
            if url.pathExtension == "bin" { return try decoder.setBigrams(image: FlatImage(contentsOf: url, kind: .bigrams)) }
            let rows = try loadBigrams(from: url)
            return rows.isEmpty ? nil : decoder.setBigrams(rows)
        }
    }

    /// load 返回 nil 表示读到了但没有内容，和坏了一样换下一个。
    private static func loadResource<T>(_ name: String, resourceDirectory: URL?, sourceDirectory: URL?,
                                        using load: (URL) throws -> T?) throws -> T {
        let urls = [resourceDirectory?.appendingPathComponent("\(name).bin"),
                    resourceDirectory?.appendingPathComponent("\(name).txt"),
                    sourceDirectory?.appendingPathComponent("\(name).txt")].compactMap { $0 }
        var failure: Error?
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            do {
                guard let loaded = try load(url) else { throw CocoaError(.fileReadCorruptFile) }
                return loaded
            } catch {
                failure = error
            }
        }
        if let failure { throw ResourceError.corrupt(name, failure) }
        throw ResourceError.missing(name)
    }

    /// 英文词表。
    public static func defaultURL() -> URL? { url(named: "words-en") }

    /// 找词表：先找 App 包里的（文本，或打包时生成的紧凑格式 .bin），再找源码仓库里的（`swift run` 开发时）。
    public static func url(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "txt") { return url }
        if let url = Bundle.main.url(forResource: name, withExtension: "bin") { return url }
        guard let repo = developmentSourceDirectory?.appendingPathComponent("\(name).txt") else { return nil }
        return FileManager.default.fileExists(atPath: repo.path) ? repo : nil
    }

    private static var developmentSourceDirectory: URL? {
        Bundle.main.bundleURL.pathExtension == "app" ? nil : sourceDirectory
    }

    package static let sourceDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources", isDirectory: true)
}

/// 可复现的随机数，给合成轨迹用。
public struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    public mutating func gaussian() -> Double {
        let u1 = Double.random(in: Double.ulpOfOne..<1, using: &self)
        let u2 = Double.random(in: 0..<1, using: &self)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

/// 生成“像人画的”滑动轨迹：经过每个字母键附近，段与段之间是弯曲的。
/// 用于自动评测和截图，不代表真实用户的轨迹分布。
public enum SwipeSynth {
    /// - Parameter sloppy: 模拟真人习惯：拐弯处冲过头再折回、起笔带小钩、手抖更明显。
    public static func path(for word: String, noise: Double, sloppy: Bool = false,
                            rng: inout SeededRandom) -> [CGPoint] {
        let keys = SwipeRecognizer.keyPath(for: word)
        guard !keys.isEmpty else { return [] }
        var waypoints = keys.map {
            CGPoint(x: $0.x + noise * rng.gaussian(), y: $0.y + noise * rng.gaussian())
        }
        if sloppy { waypoints = overshoot(waypoints, rng: &rng) }
        // 调试用：SWIPE_SHRINK=0.75 表示整条轨迹朝重心缩小到 75%（模拟偷懒抄近路、画得偏小）。
        if let f = ProcessInfo.processInfo.environment["SWIPE_SHRINK"].flatMap(Double.init), f > 0 {
            let cx = waypoints.map(\.x).reduce(0, +) / CGFloat(waypoints.count)
            let cy = waypoints.map(\.y).reduce(0, +) / CGFloat(waypoints.count)
            waypoints = waypoints.map { CGPoint(x: cx + ($0.x - cx) * f, y: cy + ($0.y - cy) * f) }
        }
        let jitter = sloppy ? 0.05 : 0.02
        var out = [waypoints[0]]
        for i in 1..<max(waypoints.count, 1) {
            let a = waypoints[i - 1], b = waypoints[i]
            let len = a.distance(to: b)
            let bend = 0.25 * Double(len) * rng.gaussian() * (noise / 0.25)
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let nx = len > 0 ? -(b.y - a.y) / len : 0, ny = len > 0 ? (b.x - a.x) / len : 0
            let ctrl = CGPoint(x: mid.x + nx * bend, y: mid.y + ny * bend)
            let steps = max(3, Int(len * 10))
            for s in 1...steps {
                let t = CGFloat(s) / CGFloat(steps)
                let x = (1 - t) * (1 - t) * a.x + 2 * (1 - t) * t * ctrl.x + t * t * b.x
                let y = (1 - t) * (1 - t) * a.y + 2 * (1 - t) * t * ctrl.y + t * t * b.y
                out.append(CGPoint(x: x + jitter * rng.gaussian(), y: y + jitter * rng.gaussian()))
            }
        }
        return out
    }

    /// 在每个拐点沿来的方向多走 0.2–1.2 键宽再折回；起点前加一个小钩；终点再冲过一点。
    static func overshoot(_ w: [CGPoint], rng: inout SeededRandom) -> [CGPoint] {
        guard w.count >= 2 else { return w }
        func unit(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            let d = max(a.distance(to: b), 0.001)
            return CGPoint(x: (b.x - a.x) / d, y: (b.y - a.y) / d)
        }
        var out: [CGPoint] = []
        let u0 = unit(w[0], w[1])
        let hook = CGFloat.random(in: 0.1...0.3, using: &rng)
        out.append(CGPoint(x: w[0].x - u0.y * hook, y: w[0].y + u0.x * hook))
        out.append(w[0])
        for i in 1..<w.count {
            out.append(w[i])
            let u = unit(w[i - 1], w[i])
            // 真人记录（2026-11-27）里拐弯处常冲出 1 个键宽以上。
            let over = CGFloat.random(in: 0.2...1.2, using: &rng)
            out.append(CGPoint(x: w[i].x + u.x * over, y: w[i].y + u.y * over))
        }
        return out
    }
}
