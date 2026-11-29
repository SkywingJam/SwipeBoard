import Foundation
import CoreGraphics

/// 简化版 SHARK2（Kristensson & Zhai, 2004）。
///
/// 每个词按字母顺序连接键心得到“理想轨迹”，和用户轨迹按弧长重采样成同样点数后比较：
/// - 位置通道：对应点的平均距离；
/// - 形状通道：去掉位置和大小后的平均距离；
/// - 漏键惩罚：词里每个字母的键心离轨迹太远就扣分；
/// 再加上词频先验，取得分最高的几个词。坐标单位都是“键宽 = 1”。
public final class SwipeRecognizer {
    public struct Candidate: Equatable {
        public let word: String
        public let score: Double
    }

    public struct Params {
        public var startEndRadius: CGFloat = 1.6
        public var sigmaLocation: Double = 0.3
        public var sigmaShape: Double = 0.15
        public var freqWeight: Double = 0.6
        public var missSlack: Double = 0.55
        public var missWeight: Double = 15
        public var endWeight: Double = 4
        public init() {}
    }

    static let sampleCount = 48

    struct Template {
        let word: String
        let logFreq: Double
        let points: [CGPoint]
        let shape: [CGPoint]
        let letters: [CGPoint]
        let length: CGFloat
    }

    public var params = Params()
    let templates: [Template]

    public var wordCount: Int { templates.count }

    /// - Parameter lexicon: (单词, 词频计数)，只用 a–z 小写词。
    public init(lexicon: [(String, Double)], keyCenters: [Character: CGPoint] = KeyboardLayout.letterCenters) {
        let maxCount = lexicon.map(\.1).max() ?? 1
        var list: [Template] = []
        list.reserveCapacity(lexicon.count)
        for (word, count) in lexicon {
            let pts = Self.keyPath(for: word, centers: keyCenters)
            // 去重后只剩一个键的词（a、i、ll）没法滑，点击输入。
            guard pts.count >= 2 else { continue }
            let resampled = Geometry.resample(pts, count: Self.sampleCount)
            list.append(Template(
                word: word,
                logFreq: log(count / maxCount),
                points: resampled,
                shape: Geometry.normalizeShape(resampled),
                letters: pts,
                length: Geometry.pathLength(pts)))
        }
        templates = list
    }

    /// 词在键盘上的理想轨迹：字母键心连线，连续重复字母只算一次。
    public static func keyPath(for word: String, centers: [Character: CGPoint] = KeyboardLayout.letterCenters) -> [CGPoint] {
        var pts: [CGPoint] = []
        var last: Character?
        for c in word where c != last {
            last = c
            if let p = centers[c] { pts.append(p) }
        }
        return pts
    }

    /// 一个候选词的原始特征，打分前的中间量。调参工具直接用它，避免重复计算。
    public struct Features {
        public let word: String
        public let location: Double
        public let shape: Double
        public let miss: Double
        public let ends: Double
        public let logFreq: Double
    }

    public func score(_ f: Features) -> Double {
        let p = params
        return -(f.location * f.location) / (2 * p.sigmaLocation * p.sigmaLocation)
            - (f.shape * f.shape) / (2 * p.sigmaShape * p.sigmaShape)
            - p.missWeight * f.miss
            - p.endWeight * f.ends
            + p.freqWeight * f.logFreq
    }

    public func recognize(_ rawInput: [CGPoint], limit: Int = 3) -> [Candidate] {
        let scored = features(rawInput).map { Candidate(word: $0.word, score: score($0)) }
        return Array(scored.sorted { $0.score > $1.score }.prefix(limit))
    }

    /// 起止点附近、长度相近的词才计算特征。
    public func features(_ rawInput: [CGPoint]) -> [Features] {
        guard rawInput.count >= 2 else { return [] }
        let input = Geometry.resample(rawInput, count: Self.sampleCount)
        let inputShape = Geometry.normalizeShape(input)
        let inputLength = Geometry.pathLength(rawInput)
        let dense = Geometry.resample(rawInput, count: max(Self.sampleCount, Int(inputLength * 6)))
        guard let first = input.first, let last = input.last else { return [] }

        let p = params
        var out: [Features] = []
        for t in templates {
            let dStart = t.points[0].distance(to: first)
            let dEnd = t.points[t.points.count - 1].distance(to: last)
            guard dStart < p.startEndRadius, dEnd < p.startEndRadius else { continue }
            guard inputLength < t.length * 2 + 1.5, t.length < inputLength * 2 + 1.5 else { continue }

            var loc = 0.0, shape = 0.0
            for i in 0..<Self.sampleCount {
                loc += Double(input[i].distance(to: t.points[i]))
                shape += Double(inputShape[i].distance(to: t.shape[i]))
            }
            loc /= Double(Self.sampleCount)
            shape /= Double(Self.sampleCount)

            var miss = 0.0
            for letter in t.letters {
                var best = CGFloat.greatestFiniteMagnitude
                for q in dense { best = min(best, q.distance(to: letter)) }
                let over = max(0, Double(best) - p.missSlack)
                miss += over * over
            }
            out.append(Features(word: t.word, location: loc, shape: shape, miss: miss,
                                ends: Double(dStart * dStart + dEnd * dEnd), logFreq: t.logFreq))
        }
        return out
    }
}

package enum Geometry {
    package static func pathLength(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count { total += pts[i - 1].distance(to: pts[i]) }
        return total
    }

    /// 按弧长等距重采样成 count 个点。
    static func resample(_ pts: [CGPoint], count: Int) -> [CGPoint] {
        guard let first = pts.first else { return [] }
        let total = pathLength(pts)
        guard total > 0, count > 1 else { return Array(repeating: first, count: count) }
        let step = total / CGFloat(count - 1)
        var out = [first]
        var prev = first
        var acc: CGFloat = 0
        var i = 1
        while i < pts.count && out.count < count {
            let cur = pts[i]
            let d = prev.distance(to: cur)
            if d > 0 && acc + d >= step {
                let t = (step - acc) / d
                let q = CGPoint(x: prev.x + t * (cur.x - prev.x), y: prev.y + t * (cur.y - prev.y))
                out.append(q)
                prev = q
                acc = 0
            } else {
                acc += d
                prev = cur
                i += 1
            }
        }
        while out.count < count { out.append(pts[pts.count - 1]) }
        return out
    }

    /// 去掉平移和缩放：以重心为原点，按包围盒的长边缩放到 1。
    static func normalizeShape(_ pts: [CGPoint]) -> [CGPoint] {
        guard !pts.isEmpty else { return pts }
        var minX = CGFloat.greatestFiniteMagnitude, minY = minX
        var maxX = -minX, maxY = -minX
        var cx: CGFloat = 0, cy: CGFloat = 0
        for p in pts {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
            cx += p.x; cy += p.y
        }
        cx /= CGFloat(pts.count); cy /= CGFloat(pts.count)
        let scale = max(maxX - minX, maxY - minY, 0.001)
        return pts.map { CGPoint(x: ($0.x - cx) / scale, y: ($0.y - cy) / scale) }
    }
}
