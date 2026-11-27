import Foundation
import CoreGraphics

public enum Lexicon {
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

    /// 英文词表。
    public static func defaultURL() -> URL? { url(named: "words-en") }

    /// 找词表：先找 App 包里的，再找源码仓库里的（`swift run` 开发时）。
    public static func url(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "txt") { return url }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/\(name).txt")
        return FileManager.default.fileExists(atPath: repo.path) ? repo : nil
    }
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
    public static func path(for word: String, noise: Double, rng: inout SeededRandom) -> [CGPoint] {
        let keys = SwipeRecognizer.keyPath(for: word)
        guard !keys.isEmpty else { return [] }
        let waypoints = keys.map {
            CGPoint(x: $0.x + noise * rng.gaussian(), y: $0.y + noise * rng.gaussian())
        }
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
                out.append(CGPoint(x: x + 0.02 * rng.gaussian(), y: y + 0.02 * rng.gaussian()))
            }
        }
        return out
    }
}
