// Frozen from 6ac6980cfbb61f35ab812186d125e856e63c64b9 for decoder equivalence checks.
// Only swipecheck builds this reference. Keep its scoring and traversal independent of PathDecoder.
import Foundation
import CoreGraphics
import SwipeCore

struct ReferenceSwipeCandidate: Equatable {
    /// 要输出的文字：英文是用空格连起来的单词，拼音是连在一起的字母。
    let text: String
    /// 组成它的单元（单词或拼音词）。
    let units: [String]
    /// 显示用的提示，拼音模式下是对应的常用汉字。
    let hint: String?
    let score: Double
}

/// 按顺序对齐键位的解码器，一笔可以是一个或几个单元（英文单词、拼音词）。
///
/// 做法：
/// 1. 轨迹按弧长重采样成 N 个点。
/// 2. 一串键 k1…km 的代价 = 每个键离它对齐到的轨迹点的距离，加上轨迹各段离对应键间连线的距离。
///    第一个键对齐到起点，最后一个键对齐到终点，中间单调向前；用动态规划求最小值。
///    相邻两键之间的那段轨迹代价可以写成前缀和之差，所以每加一个键只要 O(N)。
/// 3. 在词表前缀树上做束搜索：每走一个字母就加一个键；走到词尾时可以接着从树根走下一个词，
///    这样一笔就能打出 “what is”、“wo de”。
/// 4. 总分 = 对齐代价 + 语言模型代价（−log 词频）+ 每多一个词的固定代价。
final class ReferencePathDecoder {
    struct Params {
        /// 每个键对齐点的距离权重（单位：键宽²）。
        var keyWeight: Double = 1.0
        /// 轨迹偏离键间连线的权重（按点平均）。
        var lineWeight: Double = 2.0
        /// 轨迹在两键之间往回走的距离的权重。防止来回折返的轨迹被当成一条直线。
        var backWeight: Double = 2.0
        /// 词频权重。
        var freqWeight: Double = 0.35
        /// 每多一个词的代价。
        var wordPenalty: Double = 0.1875
        /// 起点离第一个键超过这个距离就不考虑这个键。
        var startRadius: CGFloat = 1.6
        var beamWidth: Int = 600
        /// 一笔里有多个单元时，每个单元都必须在词表前这么多名内，避免拼出罕见缩写（如 “weather rr”）。
        /// 只有一个单元时不限。
        var phraseVocab: Int = 5000
        var maxUnits: Int = 3
        /// 明显停顿附近没有这个候选的字母时的扣分权重（0 表示不用停顿）。
        /// 默认关闭：2026-11-28 在 105 笔真人采样上试过 1–16，没有提升，4 以上反而让中文变差（见 docs/status.md）。
        var pauseWeight: Double = 0
        /// 停顿离候选最近的字母超过这个距离（键宽）才扣分。
        var pauseSlack: CGFloat = 0.6
        /// 每个键宽的轨迹取多少个采样点。轨迹长时点数跟着变多，来回折返多的词（如 shujuji）不会被抹平。
        /// 0 表示不论长短都取 minSamples 个（旧做法）。
        var samplesPerKey: Double = 4
        var minSamples: Int = 32
        var maxSamples: Int = 96
        init() {}
    }

    var params = Params()
    /// 上一笔的首选也可能认错。第一单元把二元组代价与一元词频混合。
    private static let previousStrokeContextWeight = 0.65
    private static let minPairConfirmations = 2
    private static let pairContextWeight = 0.65
    private static let pairPredictionBoost = 0.015

    /// 前缀树。children 按 a–z 存 26 个子节点下标，-1 表示没有。
    private var children: [Int32] = []
    private var letterOf: [UInt8] = []
    private var unitAt: [Int32] = []
    private var units: [(text: String, cost: Double, hint: String?)] = []
    private var unitCounts: [Double] = []
    private var unitIndex: [String: Int] = [:]
    /// 二元组：键 = 前一单元 << 32 | 后一单元，值 = −log P(后 | 前)。
    private var bigramCost: [Int64: Double] = [:]
    /// 没有二元组时退回单词词频，再乘这个系数（“stupid backoff”）。
    var backoff: Double = 0.4
    var hasBigrams: Bool { !bigramCost.isEmpty }
    /// 每个词后面最常接的几个词（按 P(后 | 前) 从高到低），下一个词推荐用。
    private var followers: [Int: [Int]] = [:]
    private let joiner: String
    private let keyCenters: [CGPoint]

    var unitCount: Int { units.count }

    /// - Parameters:
    ///   - entries: (单元, 词频, 提示)。单元只含 a–z。
    ///   - joiner: 多个单元输出时的连接符，英文用空格，拼音用空串。
    init(entries: [(String, Double, String?)], joiner: String,
                keyCenters: [Character: CGPoint] = KeyboardLayout.letterCenters) {
        self.joiner = joiner
        if !joiner.isEmpty { params.lineWeight = 4 }
        var centers = [CGPoint](repeating: .zero, count: 26)
        for (c, p) in keyCenters {
            if let a = c.asciiValue, a >= 97, a < 123 { centers[Int(a) - 97] = p }
        }
        self.keyCenters = centers
        let total = entries.reduce(0) { $0 + $1.1 }
        newNode(letter: 255)
        for (text, count, hint) in entries {
            let letters = text.utf8.map { Int($0) - 97 }
            guard !letters.isEmpty, letters.allSatisfy({ $0 >= 0 && $0 < 26 }) else { continue }
            var node = 0
            for l in letters {
                let idx = node * 26 + l
                if children[idx] < 0 {
                    let n = newNode(letter: UInt8(l))
                    children[idx] = Int32(n)
                }
                node = Int(children[idx])
            }
            guard unitAt[node] < 0 else { continue }
            unitAt[node] = Int32(units.count)
            unitIndex[text] = units.count
            unitCounts.append(count)
            units.append((text, -log(count / total), hint))
        }
    }

    /// 载入二元组（前一个词、后一个词、次数）。计数要和词表的词频来自同一份语料。
    func setBigrams(_ pairs: [(String, String, Double)]) {
        var map: [Int64: Double] = [:]
        for (a, b, c) in pairs {
            guard let i = unitIndex[a], let j = unitIndex[b], unitCounts[i] > 0 else { continue }
            let p = min(1, c / unitCounts[i])
            map[Int64(i) << 32 | Int64(j)] = -log(p)
        }
        bigramCost = map
        var lists: [Int: [(Int, Double)]] = [:]
        for (key, cost) in map { lists[Int(key >> 32), default: []].append((Int(key & 0xffff_ffff), cost)) }
        followers = lists.mapValues { l in l.sorted { $0.1 < $1.1 || ($0.1 == $1.1 && $0.0 < $1.0) }.prefix(8).map(\.0) }
    }

    /// 下一个词推荐：word 后面最常接的词（最多 limit 个）。没有这个词或没有二元组数据时为空。
    func nextWords(after word: String, limit: Int = 3) -> [String] {
        nextWords(after: word, limit: limit, userLexicon: nil)
    }

    func nextWords(after word: String, limit: Int = 3, userLexicon: UserLexicon?) -> [String] {
        guard limit > 0 else { return [] }
        let previous = word.lowercased()
        let previousID = unitIndex[previous]
        let corpus = previousID.flatMap { followers[$0] } ?? []
        let learned = joiner.isEmpty ? [:] : userLexicon?.followers(after: previous) ?? [:]
        guard learned.values.contains(where: { $0 >= Self.minPairConfirmations }) else {
            return corpus.prefix(limit).map { units[$0].text }
        }

        func probability(_ next: Int) -> Double {
            guard let previousID, let cost = bigramCost[Self.pairKey(previousID, next)] else { return 0 }
            return exp(-cost)
        }
        var scores = Dictionary(uniqueKeysWithValues: corpus.map { (units[$0].text, probability($0)) })
        for (next, count) in learned where count >= Self.minPairConfirmations {
            let base = unitIndex[next].map(probability) ?? 0
            scores[next] = base + Self.pairPredictionBoost * Double(count)
        }
        return scores.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            let a = unitIndex[$0.key] ?? Int.max, b = unitIndex[$1.key] ?? Int.max
            return a == b ? $0.key < $1.key : a < b
        }.prefix(limit).map(\.key)
    }

    private static func pairKey(_ previous: Int, _ next: Int) -> Int64 {
        Int64(previous) << 32 | Int64(next)
    }

    @discardableResult
    private func newNode(letter: UInt8) -> Int {
        children.append(contentsOf: repeatElement(-1, count: 26))
        letterOf.append(letter)
        unitAt.append(-1)
        return letterOf.count - 1
    }

    private struct State {
        var node: Int
        var lastKey: Int
        var units: [Int]
        var lm: Double
        var row: [Double]
        var best: Double
    }

    func recognize(_ rawInput: [CGPoint], limit: Int = 3, context: String? = nil,
                          times: [Double]? = nil) -> [ReferenceSwipeCandidate] {
        recognize(rawInput, limit: limit, context: context, times: times, userLexicon: nil)
    }

    func recognize(_ rawInput: [CGPoint], limit: Int = 3, context: String? = nil,
                          times: [Double]? = nil, userLexicon: UserLexicon?) -> [ReferenceSwipeCandidate] {
        guard rawInput.count >= 2 else { return [] }
        let p = params
        let kind: Language.Kind = joiner.isEmpty ? .pinyin : .english
        let personal = userLexicon?.snapshot(in: kind) ?? (words: [:], pairs: [:])
        let learned = personal.words.isEmpty ? nil : LearnedUnits(personal.words, base: self, kind: kind)
        func id(for word: String) -> Int? { unitIndex[word] ?? learned?.index[word] }
        let contextUnit = context.flatMap { id(for: $0.lowercased()) }
        var pairBonuses: [Int64: Double] = [:]
        for (previous, followers) in personal.pairs {
            guard let previousID = id(for: previous) else { continue }
            for (next, count) in followers where count >= Self.minPairConfirmations {
                guard let nextID = id(for: next) else { continue }
                pairBonuses[Self.pairKey(previousID, nextID)] = Self.pairContextWeight * log(Double(count))
            }
        }
        func unit(_ id: Int) -> (text: String, cost: Double, hint: String?) {
            if id < units.count { return units[id] }
            return (learned!.words[id - units.count], -log(1e-6), nil)
        }
        let backoffCost = -log(backoff)
        let useCorpusContext = hasBigrams
        let usePersonalContext = !pairBonuses.isEmpty
        func cost(_ id: Int, after previousUnitInStroke: Int?) -> Double {
            let unigram = unit(id).cost
            guard let prev = previousUnitInStroke ?? contextUnit, useCorpusContext || usePersonalContext else { return unigram }
            let key = Self.pairKey(prev, id)
            let bonus = usePersonalContext ? pairBonuses[key] ?? 0 : 0
            if !useCorpusContext, bonus == 0 { return unigram }
            let corpus = useCorpusContext ? bigramCost[key] ?? (unigram + backoffCost) : unigram
            let conditional = corpus - bonus
            guard previousUnitInStroke == nil else { return conditional }
            let weight = Self.previousStrokeContextWeight
            return (1 - weight) * unigram + weight * conditional
        }
        func child(_ edge: Int) -> Int {
            let base = edge < children.count ? Int(children[edge]) : -1
            return base >= 0 ? base : learned?.children[edge] ?? -1
        }
        func canJoin(_ id: Int) -> Bool {
            id < p.phraseVocab || id >= units.count
        }
        let length = Double(ReferenceGeometry.pathLength(rawInput))
        let n = p.samplesPerKey > 0
            ? min(p.maxSamples, max(p.minSamples, Int(min(length * p.samplesPerKey, Double(p.maxSamples))) + 1))
            : p.minSamples
        let pts = ReferenceGeometry.resample(rawInput, count: n)
        let inf = Double.infinity

        // 每个键到每个轨迹点的距离²，提前算好。
        var keyDist = [Double](repeating: 0, count: 26 * n)
        for k in 0..<26 {
            let c = keyCenters[k]
            for i in 0..<n {
                let dx = Double(pts[i].x - c.x), dy = Double(pts[i].y - c.y)
                keyDist[k * n + i] = dx * dx + dy * dy
            }
        }
        // 键 a→b 的连线：每个点到线段距离²的前缀和（pre），以及沿 a→b 方向往回走的距离的前缀和（back）。
        // 按需计算并缓存。
        var lineCache: [Int: (pre: [Double], back: [Double])] = [:]
        func linePrefix(_ a: Int, _ b: Int) -> (pre: [Double], back: [Double]) {
            let key = a * 26 + b
            if let v = lineCache[key] { return v }
            let s = keyCenters[a], e = keyCenters[b]
            let len = max(s.distance(to: e), 0.001)
            let ux = Double((e.x - s.x) / len), uy = Double((e.y - s.y) / len)
            var pre = [Double](repeating: 0, count: n + 1)
            var back = [Double](repeating: 0, count: n)
            for i in 0..<n {
                pre[i + 1] = pre[i] + Double(ReferenceGeometry.distanceSquared(pts[i], segment: s, e))
                if i > 0 {
                    let along = Double(pts[i].x - pts[i - 1].x) * ux + Double(pts[i].y - pts[i - 1].y) * uy
                    back[i] = back[i - 1] + max(0, -along)
                }
            }
            lineCache[key] = (pre, back)
            return (pre, back)
        }
        let lineScale = p.lineWeight / Double(n)

        func advance(_ row: [Double], from a: Int, to b: Int) -> [Double] {
            var out = [Double](repeating: inf, count: n)
            let (pre, back) = linePrefix(a, b)
            let bw = p.backWeight
            var runMin = inf
            for i in 1..<n {
                // 前一个键对齐在 i' < i；点 i'+1…i 归这一段，i'→i 之间的移动也归这一段。
                let prev = row[i - 1]
                if prev < inf { runMin = min(runMin, prev - lineScale * pre[i] - bw * back[i - 1]) }
                if runMin < inf {
                    out[i] = runMin + lineScale * pre[i + 1] + bw * back[i] + p.keyWeight * keyDist[b * n + i]
                }
            }
            return out
        }

        func expand(_ s: State) -> [State] {
            var out: [State] = []
            let base = s.node * 26
            for l in 0..<26 {
                let child = child(base + l)
                guard child >= 0 else { continue }
                // 连续相同字母（hello 的 ll、is so 的 s s）不增加新键。
                let row = l == s.lastKey ? s.row : advance(s.row, from: s.lastKey, to: l)
                let best = row.min() ?? inf
                guard best < inf else { continue }
                out.append(State(node: child, lastKey: l, units: s.units, lm: s.lm, row: row, best: best))
            }
            return out
        }

        var beam: [State] = []
        let startR2 = Double(p.startRadius * p.startRadius)
        for k in 0..<26 {
            let child = child(k)
            guard child >= 0, keyDist[k * n] < startR2 else { continue }
            var row = [Double](repeating: inf, count: n)
            row[0] = p.keyWeight * keyDist[k * n]
            beam.append(State(node: child, lastKey: k, units: [], lm: 0, row: row, best: row[0]))
        }

        var finished: [(units: [Int], score: Double)] = []
        var bestFinished = inf
        let margin = 25.0

        while !beam.isEmpty {
            var next: [State] = []
            for s in beam {
                // 走到词尾：记录完整结果，或从树根接下一个词。
                let baseUnit = s.node < unitAt.count ? Int(unitAt[s.node]) : -1
                let u = baseUnit >= 0 ? baseUnit : learned?.terminal[s.node] ?? -1
                // 词表按词频排序，下标就是名次。
                let usable = u >= 0 && (s.units.isEmpty || canJoin(u))
                if usable {
                    // 一笔里同一个单元只加一次，避免重复词凭个人词频占优。
                    let bonus = learned?.bonus[u].map { s.units.contains(u) ? 0 : $0 } ?? 0
                    let lm = s.lm + p.freqWeight * cost(u, after: s.units.last) - bonus
                        + (s.units.isEmpty ? 0 : p.wordPenalty)
                    let end = s.row[n - 1]
                    if end < inf {
                        let total = end + lm
                        finished.append((s.units + [u], total))
                        bestFinished = min(bestFinished, total)
                    }
                    if s.units.count + 1 < p.maxUnits, canJoin(u) {
                        next.append(contentsOf: expand(State(node: 0, lastKey: s.lastKey, units: s.units + [u],
                                                             lm: lm, row: s.row, best: s.best)))
                    }
                }
                next.append(contentsOf: expand(s))
            }
            next = next.filter { $0.best + $0.lm < bestFinished + margin }
            if next.count > p.beamWidth {
                next.sort { $0.best + $0.lm < $1.best + $1.lm }
                next.removeLast(next.count - p.beamWidth)
            }
            beam = next
        }

        finished.sort { $0.score < $1.score }
        // 明显的停顿：真人记录里 85% 落在想打的字母键上（随便一个轨迹点只有 68%）。
        // 对前面一批候选按“停顿附近有没有它的字母”重新排序。
        if p.pauseWeight > 0, let times, times.count == rawInput.count {
            let stops = Self.pauses(rawInput, times: times)
            if !stops.isEmpty {
                var seenTop = Set<String>()
                var top: [(units: [Int], score: Double)] = []
                for f in finished {
                    let key = f.units.map { String($0) }.joined(separator: ",")
                    guard seenTop.insert(key).inserted else { continue }
                    top.append(f)
                    if top.count == 30 { break }
                }
                finished = top.map { f in
                    let letters = f.units.flatMap { unit($0).text.utf8.map { Int($0) - 97 } }.filter { $0 >= 0 && $0 < 26 }
                    var penalty = 0.0
                    for s in stops {
                        let d = letters.map { keyCenters[$0].distance(to: s) }.min() ?? 0
                        let over = Double(max(0, d - p.pauseSlack))
                        penalty += over * over
                    }
                    return (f.units, f.score + p.pauseWeight * penalty)
                }.sorted { $0.score < $1.score }
            }
        }
        var seen = Set<String>()
        var result: [ReferenceSwipeCandidate] = []
        for f in finished {
            let parts = f.units.map { unit($0).text }
            let text = parts.joined(separator: joiner)
            guard seen.insert(text).inserted else { continue }
            let hints = f.units.map { unit($0).hint?.split(separator: "/").first.map(String.init) }
            let hint: String? = hints.allSatisfy({ $0 != nil })
                ? (f.units.count == 1 ? unit(f.units[0]).hint : hints.compactMap { $0 }.joined())
                : nil
            result.append(ReferenceSwipeCandidate(text: text, units: parts, hint: hint, score: -f.score))
            if result.count == limit { break }
        }
        return result
    }

    /// 词表外的英文词只加到本次识别的前缀树分支，底层词表和二元组保持原样。
    private struct LearnedUnits {
        var bonus: [Int: Double] = [:]
        var children: [Int: Int] = [:]
        var terminal: [Int: Int] = [:]
        var index: [String: Int] = [:]
        var words: [String] = []

        init(_ counts: [String: Int], base: ReferencePathDecoder, kind: Language.Kind) {
            var nextNode = base.unitAt.count
            let weight = kind == .english ? 0.18 : 0.65
            for (word, count) in counts.sorted(by: { $0.key < $1.key }) {
                let u: Int
                if let existing = base.unitIndex[word] {
                    u = existing
                } else {
                    guard kind == .english, count >= 2 else { continue }
                    u = base.units.count + words.count
                    words.append(word)
                    index[word] = u
                    var node = 0
                    for letter in word.utf8 {
                        let edge = node * 26 + Int(letter) - 97
                        if edge < base.children.count, base.children[edge] >= 0 {
                            node = Int(base.children[edge])
                        } else if let child = children[edge] {
                            node = child
                        } else {
                            children[edge] = nextNode
                            node = nextNode
                            nextNode += 1
                        }
                    }
                    terminal[node] = u
                }
                bonus[u] = weight * log1p(Double(count))
            }
        }
    }

}

extension ReferencePathDecoder {
    /// 找明显的停顿：速度低于 2 键宽/秒并持续至少 60 毫秒，且不在开头或结尾 8% 的时间里。
    /// 返回每段停顿里最慢的那个点。速度用前后各 2 个点算。
    static func pauses(_ pts: [CGPoint], times: [Double]) -> [CGPoint] {
        let n = pts.count
        guard n > 6, let total = times.last, total > 0 else { return [] }
        var speed = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let a = max(0, i - 2), b = min(n - 1, i + 2)
            let dt = (times[b] - times[a]) / 1000
            speed[i] = dt > 0 ? Double(pts[a].distance(to: pts[b])) / dt : 0
        }
        var out: [CGPoint] = []
        var i = 0
        while i < n {
            guard speed[i] < 2 else { i += 1; continue }
            var j = i
            while j + 1 < n, speed[j + 1] < 2 { j += 1 }
            if times[j] - times[i] >= 60, times[i] > 0.08 * total, times[j] < 0.92 * total {
                let k = (i...j).min { speed[$0] < speed[$1] }!
                out.append(pts[k])
            }
            i = j + 1
        }
        return out
    }
}

extension ReferenceGeometry {
    static func distanceSquared(_ p: CGPoint, segment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        var t: CGFloat = 0
        if len2 > 0 { t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) }
        let qx = a.x + t * dx - p.x, qy = a.y + t * dy - p.y
        return qx * qx + qy * qy
    }
}

enum ReferenceGeometry {
    static func pathLength(_ pts: [CGPoint]) -> CGFloat {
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
}
