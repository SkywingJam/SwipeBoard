import Foundation
import CoreGraphics

/// 一条识别结果。
public struct SwipeCandidate: Equatable {
    /// 要输出的文字：英文是用空格连起来的单词，拼音是连在一起的字母。
    public let text: String
    /// 组成它的单元（单词或拼音词）。
    public let units: [String]
    /// 显示用的提示，拼音模式下是对应的常用汉字。
    public let hint: String?
    public let score: Double
}

/// 能把一笔滑动识别成候选的东西。
public protocol StrokeRecognizer: AnyObject {
    /// - Parameters:
    ///   - context: 前一个词（上一笔的最后一个词），有二元组数据时用来判断下一个词。
    ///   - times: 每个点距按下的毫秒数（可为空）。有的话会用明显的停顿帮助判断。
    func recognize(_ points: [CGPoint], limit: Int, context: String?, times: [Double]?) -> [SwipeCandidate]
}

extension StrokeRecognizer {
    public func recognize(_ points: [CGPoint], limit: Int) -> [SwipeCandidate] {
        recognize(points, limit: limit, context: nil, times: nil)
    }
    public func recognize(_ points: [CGPoint], limit: Int, context: String?) -> [SwipeCandidate] {
        recognize(points, limit: limit, context: context, times: nil)
    }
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
public final class PathDecoder: StrokeRecognizer {
    public struct Params {
        /// 每个键对齐点的距离权重（单位：键宽²）。
        public var keyWeight: Double = 1.0
        /// 轨迹偏离键间连线的权重（按点平均）。
        public var lineWeight: Double = 2.0
        /// 轨迹在两键之间往回走的距离的权重。防止来回折返的轨迹被当成一条直线。
        public var backWeight: Double = 2.0
        /// 词频权重。
        public var freqWeight: Double = 0.35
        /// 每多一个词的代价。
        public var wordPenalty: Double = 0.1875
        /// 起点离第一个键超过这个距离就不考虑这个键。
        public var startRadius: CGFloat = 1.6
        public var beamWidth: Int = 600
        /// 一笔里有多个单元时，每个单元都必须在词表前这么多名内，避免拼出罕见缩写（如 “weather rr”）。
        /// 只有一个单元时不限。
        public var phraseVocab: Int = 5000
        public var maxUnits: Int = 3
        /// 明显停顿附近没有这个候选的字母时的扣分权重（0 表示不用停顿）。
        /// 默认关闭：2026-11-28 在 105 笔真人采样上试过 1–16，没有提升，4 以上反而让中文变差（见 docs/status.md）。
        public var pauseWeight: Double = 0
        /// 停顿离候选最近的字母超过这个距离（键宽）才扣分。
        public var pauseSlack: CGFloat = 0.6
        /// 每个键宽的轨迹取多少个采样点。轨迹长时点数跟着变多，来回折返多的词（如 shujuji）不会被抹平。
        /// 0 表示不论长短都取 minSamples 个（旧做法）。
        public var samplesPerKey: Double = 4
        public var minSamples: Int = 32
        public var maxSamples: Int = 96
        public init() {}
    }

    public var params = Params()
    static let sampleCount = 32
    /// 上一笔的首选也可能认错。第一单元把二元组代价与一元词频混合。
    private static let previousStrokeContextWeight = 0.65
    private static let minPairConfirmations = 2
    private static let pairContextWeight = 0.65
    private static let pairPredictionBoost = 0.015

    /// 前缀树。children 按 a–z 存 26 个子节点下标，-1 表示没有。
    private var children: [Int32] = []
    private var childMasks: [UInt32] = []
    private var unitAt: [Int32] = []
    private var units: [(text: String, cost: Double, hint: String?)] = []
    private var unitCounts: [Double] = []
    private var unitIndex: [String: Int] = [:]
    /// 二元组：键 = 前一单元 << 32 | 后一单元，值 = −log P(后 | 前)。
    private var bigramCost: [Int64: Double] = [:]
    /// 没有二元组时退回单词词频，再乘这个系数（“stupid backoff”）。
    public var backoff: Double = 0.4
    public var hasBigrams: Bool { !bigramCost.isEmpty }
    /// 每个词后面最常接的几个词（按 P(后 | 前) 从高到低），下一个词推荐用。
    private var followers: [Int: [Int]] = [:]
    private let joiner: String
    private let keyCenters: [CGPoint]

    public var unitCount: Int { units.count }

    /// - Parameters:
    ///   - entries: (单元, 词频, 提示)。单元只含 a–z。
    ///   - joiner: 多个单元输出时的连接符，英文用空格，拼音用空串。
    public init(entries: [(String, Double, String?)], joiner: String,
                keyCenters: [Character: CGPoint] = KeyboardLayout.letterCenters) {
        self.joiner = joiner
        if !joiner.isEmpty { params.lineWeight = 4 }
        var centers = [CGPoint](repeating: .zero, count: 26)
        for (c, p) in keyCenters {
            if let a = c.asciiValue, a >= 97, a < 123 { centers[Int(a) - 97] = p }
        }
        self.keyCenters = centers
        let total = entries.reduce(0) { $0 + $1.1 }
        newNode()
        for (text, count, hint) in entries {
            let letters = text.utf8.map { Int($0) - 97 }
            guard !letters.isEmpty, letters.allSatisfy({ $0 >= 0 && $0 < 26 }) else { continue }
            var node = 0
            for l in letters {
                let idx = node * 26 + l
                if children[idx] < 0 {
                    let n = newNode()
                    children[idx] = Int32(n)
                    childMasks[node] |= 1 << l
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
    public func setBigrams(_ pairs: [(String, String, Double)]) {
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
    public func nextWords(after word: String, limit: Int = 3) -> [String] {
        nextWords(after: word, limit: limit, userLexicon: nil)
    }

    public func nextWords(after word: String, limit: Int = 3, userLexicon: UserLexicon?) -> [String] {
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
    private func newNode() -> Int {
        children.append(contentsOf: repeatElement(-1, count: 26))
        childMasks.append(0)
        unitAt.append(-1)
        return unitAt.count - 1
    }

    private struct State {
        var node: Int
        var lastKey: Int
        var units: [Int]
        var lm: Double
        var row: UnsafePointer<Double>
        var best: Double
        var rank: Double

        init(node: Int, lastKey: Int, units: [Int], lm: Double, row: UnsafePointer<Double>, best: Double) {
            self.node = node
            self.lastKey = lastKey
            self.units = units
            self.lm = lm
            self.row = row
            self.best = best
            rank = best + lm
        }
    }

    /// 每层的行地址在层内保持有效。按块扩容，下一次用这份空间时从第一行重写。
    private final class Rows {
        private let width: Int
        private let rowsPerBlock = 128
        private var blocks: [UnsafeMutablePointer<Double>] = []
        private var used = 0

        init(width: Int) { self.width = width }

        deinit {
            for block in blocks { block.deallocate() }
        }

        func append() -> UnsafeMutablePointer<Double> {
            let block = used / rowsPerBlock
            if block == blocks.count {
                let storage = UnsafeMutablePointer<Double>.allocate(capacity: rowsPerBlock * width)
                storage.initialize(repeating: 0, count: rowsPerBlock * width)
                blocks.append(storage)
            }
            let offset = (used % rowsPerBlock) * width
            used += 1
            return blocks[block] + offset
        }

        func removeLast() { used -= 1 }
        func reset() { used = 0 }
    }

    public func recognize(_ rawInput: [CGPoint], limit: Int = 3, context: String? = nil,
                          times: [Double]? = nil) -> [SwipeCandidate] {
        recognize(rawInput, limit: limit, context: context, times: times, userLexicon: nil)
    }

    public func recognize(_ rawInput: [CGPoint], limit: Int = 3, context: String? = nil,
                          times: [Double]? = nil, userLexicon: UserLexicon?) -> [SwipeCandidate] {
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
        let length = Double(Geometry.pathLength(rawInput))
        let n = p.samplesPerKey > 0
            ? min(p.maxSamples, max(p.minSamples, Int(min(length * p.samplesPerKey, Double(p.maxSamples))) + 1))
            : p.minSamples
        let pts = Geometry.resample(rawInput, count: n)
        let inf = Double.infinity

        // 起键需要未加权的距离²。DP 使用提前加权的键、线段和回退代价。
        var keyDist = [Double](repeating: 0, count: 26 * n)
        for k in 0..<26 {
            let c = keyCenters[k]
            for i in 0..<n {
                let dx = Double(pts[i].x - c.x), dy = Double(pts[i].y - c.y)
                keyDist[k * n + i] = dx * dx + dy * dy
            }
        }
        let keyCost = keyDist.map { p.keyWeight * $0 }
        let lineScale = p.lineWeight / Double(n)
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
                pre[i + 1] = pre[i] + Double(Geometry.distanceSquared(pts[i], segment: s, e))
                if i > 0 {
                    let along = Double(pts[i].x - pts[i - 1].x) * ux + Double(pts[i].y - pts[i - 1].y) * uy
                    back[i] = back[i - 1] + max(0, -along)
                }
            }
            let costs = (pre: pre.map { lineScale * $0 }, back: back.map { p.backWeight * $0 })
            lineCache[key] = costs
            return costs
        }

        func advance(_ row: UnsafePointer<Double>, from a: Int, to b: Int,
                     into out: UnsafeMutablePointer<Double>) -> Double {
            let (pre, back) = linePrefix(a, b)
            let base = b * n
            var best = inf
            out[0] = inf
            var runMin = inf
            for i in 1..<n {
                // 前键对齐在 i' < i。保留每次加减的原顺序。
                let prev = row[i - 1]
                if prev < inf { runMin = min(runMin, prev - pre[i] - back[i - 1]) }
                let value = runMin < inf ? runMin + pre[i + 1] + back[i] + keyCost[base + i] : inf
                out[i] = value
                if value < best { best = value }
            }
            return best
        }

        func expand(_ s: State, into next: inout [State], rows: Rows) {
            let base = s.node * 26
            let baseMask = s.node < childMasks.count ? childMasks[s.node] : 0
            var mask = baseMask | (learned?.childMasks[s.node] ?? 0)
            // 只遍历存在的边，仍按 a–z 展开，同分时保留原顺序。
            while mask != 0 {
                let l = mask.trailingZeroBitCount
                mask &= mask &- 1
                let child = child(base + l)
                // 连续相同字母（hello 的 ll、is so 的 s s）不增加新键。
                let row = rows.append()
                let best: Double
                if l == s.lastKey {
                    row.update(from: s.row, count: n)
                    best = s.best
                } else {
                    best = advance(s.row, from: s.lastKey, to: l, into: row)
                }
                guard best < inf else {
                    rows.removeLast()
                    continue
                }
                next.append(State(node: child, lastKey: l, units: s.units, lm: s.lm, row: UnsafePointer(row), best: best))
            }
        }

        var currentRows = Rows(width: n)
        var nextRows = Rows(width: n)
        var beam: [State] = []
        let startR2 = Double(p.startRadius * p.startRadius)
        for k in 0..<26 {
            let child = child(k)
            guard child >= 0, keyDist[k * n] < startR2 else { continue }
            let row = currentRows.append()
            row.update(repeating: inf, count: n)
            row[0] = keyCost[k * n]
            beam.append(State(node: child, lastKey: k, units: [], lm: 0, row: UnsafePointer(row), best: row[0]))
        }

        var finished: [(units: [Int], score: Double)] = []
        var bestFinished = inf
        let margin = 25.0

        var next: [State] = []
        while !beam.isEmpty {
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
                        expand(State(node: 0, lastKey: s.lastKey, units: s.units + [u],
                                     lm: lm, row: s.row, best: s.best), into: &next, rows: nextRows)
                    }
                }
                expand(s, into: &next, rows: nextRows)
            }
            let cutoff = bestFinished + margin
            var kept = 0
            for i in next.indices where next[i].rank < cutoff {
                if i != kept { next[kept] = next[i] }
                kept += 1
            }
            next.removeLast(next.count - kept)
            if next.count > p.beamWidth {
                next.sort { $0.rank < $1.rank }
                next.removeLast(next.count - p.beamWidth)
            }
            swap(&beam, &next)
            next.removeAll(keepingCapacity: true)
            // 新 beam 的所有行都在 nextRows，同键的行也拷贝过去了。
            swap(&currentRows, &nextRows)
            nextRows.reset()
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
        var result: [SwipeCandidate] = []
        for f in finished {
            let parts = f.units.map { unit($0).text }
            let text = parts.joined(separator: joiner)
            guard seen.insert(text).inserted else { continue }
            let hints = f.units.map { unit($0).hint?.split(separator: "/").first.map(String.init) }
            let hint: String? = hints.allSatisfy({ $0 != nil })
                ? (f.units.count == 1 ? unit(f.units[0]).hint : hints.compactMap { $0 }.joined())
                : nil
            result.append(SwipeCandidate(text: text, units: parts, hint: hint, score: -f.score))
            if result.count == limit { break }
        }
        return result
    }

    /// 词表外的英文词只加到本次识别的前缀树分支，底层词表和二元组保持原样。
    private struct LearnedUnits {
        var bonus: [Int: Double] = [:]
        var children: [Int: Int] = [:]
        var childMasks: [Int: UInt32] = [:]
        var terminal: [Int: Int] = [:]
        var index: [String: Int] = [:]
        var words: [String] = []

        init(_ counts: [String: Int], base: PathDecoder, kind: Language.Kind) {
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
                        let key = Int(letter) - 97
                        let edge = node * 26 + key
                        if edge < base.children.count, base.children[edge] >= 0 {
                            node = Int(base.children[edge])
                        } else if let child = children[edge] {
                            node = child
                        } else {
                            children[edge] = nextNode
                            childMasks[node, default: 0] |= 1 << key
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

    func pinyinHintIndex(_ spelling: String, title: String) -> Int? {
        guard joiner.isEmpty, let id = unitIndex[spelling], let hint = units[id].hint else { return nil }
        return hint.split(separator: "/").firstIndex(of: Substring(title))
    }

    /// 有候选拆分时用原拆分。连写拼音优先取词表中的整项，其次取最少单元的拆法。
    public func learningUnits(for label: String, units: [String]? = nil) -> [String] {
        if let units, !units.isEmpty { return units }
        let text = label.lowercased()
        if !joiner.isEmpty { return text.split(separator: " ").map(String.init) }
        guard UserLexicon.isUnit(text) else { return [] }
        if unitIndex[text] != nil { return [text] }
        let letters = Array(text)
        var best = [[String]?](repeating: nil, count: letters.count + 1)
        best[0] = []
        for end in 1...letters.count {
            for start in 0..<end {
                guard let prefix = best[start], prefix.count < params.maxUnits,
                      best[end].map({ prefix.count + 1 < $0.count }) ?? true else { continue }
                let part = String(letters[start..<end])
                if unitIndex[part] != nil { best[end] = prefix + [part] }
            }
        }
        return best[letters.count] ?? []
    }
}

extension PathDecoder {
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

extension Geometry {
    static func distanceSquared(_ p: CGPoint, segment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        var t: CGFloat = 0
        if len2 > 0 { t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) }
        let qx = a.x + t * dx - p.x, qy = a.y + t * dy - p.y
        return qx * qx + qy * qy
    }
}

/// 旧的单词识别器也按同一个接口提供结果，便于对比。
extension SwipeRecognizer: StrokeRecognizer {
    public func recognize(_ points: [CGPoint], limit: Int, context: String?, times: [Double]?) -> [SwipeCandidate] {
        let found: [Candidate] = recognize(points, limit: limit)
        return found.map { SwipeCandidate(text: $0.word, units: [$0.word], hint: nil, score: $0.score) }
    }
}

extension PathDecoder {
    /// 按名字载入词表建解码器。英文（words-en）会顺带载入二元组 bigrams-en（如果有，且 withBigrams 为 true）。
    public static func load(_ name: String, withBigrams: Bool = true) throws -> PathDecoder? {
        let e: [(word: String, count: Double, hint: String?)]
        do { e = try Lexicon.loadEntries(named: name) }
        catch Lexicon.ResourceError.missing { return nil }
        let d = PathDecoder(entries: e.map { ($0.word, $0.count, $0.hint) }, joiner: name == "words-en" ? " " : "")
        if withBigrams, name == "words-en" {
            do { d.setBigrams(try Lexicon.loadBigrams(named: "bigrams-en")) }
            catch Lexicon.ResourceError.missing { }
        }
        return d
    }
}
