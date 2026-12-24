import Foundation
import CoreGraphics
import simd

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
public final class PathDecoder: StrokeRecognizer {
    public struct Params {
        public var keyWeight: Double = 1.0
        public var lineWeight: Double = 2.0
        public var backWeight: Double = 2.0
        public var freqWeight: Double = 0.35
        public var wordPenalty: Double = 0.1875
        public var startRadius: CGFloat = 1.6
        public var beamWidth: Int = 600
        public var phraseVocab: Int = 5000
        public var maxUnits: Int = 3
        public var pauseWeight: Double = 0
        public var pauseSlack: CGFloat = 0.6
        public var samplesPerKey: Double = 4
        public var minSamples: Int = 32
        public var maxSamples: Int = 96
        // 下面几项用来区分轨迹相近的词（2026-12-13，见 docs/experiments.md“相近轨迹混淆”）。
        // 用 `disambiguationOff()` 全部关掉时，结果和加这几项之前逐位一样。
        /// 第一个字母（对齐轨迹起点）的键距代价乘这个倍数。
        public var startKeyWeight: Double = 1.5
        /// 最后一个字母（对齐轨迹终点）的键距代价乘这个倍数：松手时常冲过最后一个键。英文解码器默认 0.85（见 init）。
        public var endKeyWeight: Double = 1
        /// 大于 0 时键距代价改成 Huber：离键心超过这么多键宽的部分按线性增长，不再按平方，个别歪得远的点不至于压倒整个词。
        /// 英文解码器默认 0.6（见 init）。拼音不用这项和上一项：zongyi 和 zhongguo 这类只差最后一个字母的词会更难分。
        public var keyHuber: Double = 0
        /// 拐角重排：轨迹上方向明显改变的点（拐角）按先后顺序对候选词的字母，对不上的距离加罚。0 表示关闭。
        public var cornerWeight: Double = 0.5
        /// 拐角离对应的字母键心超过这么多键宽才开始罚。
        public var cornerSlack: Double = 0.35
        /// 方向改变不小于这个角度（度）算拐角。
        public var cornerAngle: Double = 25
        /// 找拐角时按这个间距（键宽）重采样，每点比较前后各 cornerWindow 个点的方向。
        public var cornerSpacing: Double = 0.25
        public var cornerWindow: Int = 3
        /// 拐角重排看前几个不同的候选。
        public var rerankCount: Int = 30
        fileprivate var averagePinyinBonus = true
        public init() {}

        /// 关闭首尾键权重、Huber 键距、拐角重排和拼音个人加分平均。冻结的旧版解码器对比用它。
        public func disambiguationOff() -> Params {
            var q = self
            q.startKeyWeight = 1
            q.endKeyWeight = 1
            q.keyHuber = 0
            q.cornerWeight = 0
            q.averagePinyinBonus = false
            return q
        }

        /// 按名字改一个数值参数（评测和调参用）。名字不认识时返回 false。
        public mutating func set(_ name: String, _ value: Double) -> Bool {
            switch name {
            case "keyWeight": keyWeight = value
            case "lineWeight": lineWeight = value
            case "backWeight": backWeight = value
            case "freqWeight": freqWeight = value
            case "wordPenalty": wordPenalty = value
            case "startRadius": startRadius = CGFloat(value)
            case "beamWidth": beamWidth = Int(value)
            case "phraseVocab": phraseVocab = Int(value)
            case "pauseWeight": pauseWeight = value
            case "pauseSlack": pauseSlack = CGFloat(value)
            case "samplesPerKey": samplesPerKey = value
            case "cornerWeight": cornerWeight = value
            case "cornerSlack": cornerSlack = value
            case "cornerAngle": cornerAngle = value
            case "cornerSpacing": cornerSpacing = value
            case "cornerWindow": cornerWindow = Int(value)
            case "rerankCount": rerankCount = Int(value)
            case "startKeyWeight": startKeyWeight = value
            case "keyHuber": keyHuber = value
            case "endKeyWeight": endKeyWeight = value
            default: return false
            }
            return true
        }
    }

    public var params = Params()
    static let sampleCount = 32
    private static let previousStrokeContextWeight = 0.65
    private static let minPairConfirmations = 2
    private static let pairContextWeight = 0.65
    private static let pairPredictionBoost = 0.015

    // MARK: - 压缩前缀树 (CSR)
    // 每个节点：childMasks[node] 的第 l 位表示是否存在字母 l 的边；
    // 子节点按 a–z 顺序紧凑存放在 packedChildren[childBase[node]..]。
    private var childMasks: UnsafeBufferPointer<UInt32> { lexicon.childMasks }
    private var childBase: UnsafeBufferPointer<Int32> { lexicon.childBase }
    private var packedChildren: UnsafeBufferPointer<Int32> { lexicon.packedChildren }
    private var unitAt: UnsafeBufferPointer<Int32> { lexicon.unitAt }

    // MARK: - 紧凑词表存储（扁平 UTF-8 字节池，避免 11 万个独立 String 堆分配）
    private var unitCosts: UnsafeBufferPointer<Double> { lexicon.unitCosts }

    /// 数组都在这两份只读数据里：App 里是映射的文件，读文本时是内存里现建的同样字节（见 FlatImage）。
    package let lexiconImage: FlatImage
    package private(set) var bigramImage: FlatImage?
    private let lexicon: LexiconTables
    private var bigrams: BigramTables?
    public var backoff: Double = 0.4
    public var hasBigrams: Bool { bigrams != nil }

    private let joiner: String
    private let keyCenters: [CGPoint]

    // 个人词库编译结果缓存：同一个 UserLexicon 对象、revision 没变时复用。
    // 用弱引用比对象本身，不用 ObjectIdentifier：旧词库释放后新词库可能落在同一地址、revision 也从 1 开始。
    private struct LearnedCacheEntry {
        weak var lexicon: UserLexicon?
        let revision: UInt64
        let compiled: CompiledLearned
    }
    private let learnedLock = NSLock()
    private var cachedLearned: LearnedCacheEntry?

    public var unitCount: Int { unitCosts.count }

    /// 各数组的项数和字节数，给 `swipecheck --load-profile` 用。
    package var storageReport: [(name: String, count: Int, bytes: Int)] {
        func row<T>(_ name: String, _ a: UnsafeBufferPointer<T>) -> (name: String, count: Int, bytes: Int) {
            (name, a.count, a.count * MemoryLayout<T>.stride)
        }
        let l = lexicon
        return [row("childMasks", l.childMasks), row("childBase", l.childBase), row("packedChildren", l.packedChildren),
                row("unitAt", l.unitAt), row("unitCosts", l.unitCosts), row("unitCounts", l.unitCounts),
                row("textBytes", l.textBytes), row("textOffsets", l.textOffsets), row("hintBytes", l.hintBytes),
                row("hintOffsets", l.hintOffsets)] + (bigrams.map { b in
                    [row("bigramOffsets", b.offsets), row("bigramTargets", b.targets), row("bigramCosts", b.costs),
                     row("followerOffsets", b.followerOffsets), row("followerIds", b.followerIds)]
                } ?? [])
    }

    /// 词表里第 id 个词，和文本里的顺序一样。
    package func unit(at id: Int) -> (text: String, hint: String?, cost: Double) { (unitText(id), unitHint(id), unitCosts[id]) }
    package var bigramCount: Int { bigrams?.targets.count ?? 0 }
    package func bigramCost(_ previous: String, _ next: String) -> Double? {
        findUnit(previous).flatMap { a in findUnit(next).flatMap { lookupBigram(a, $0) } }
    }

    /// 判断某个单元是否在词表前 limit 名内（给 DailyRecorder 复用，避免重复读盘和建 4 万词 Set）。
    public func isTopWord(_ word: String, limit: Int) -> Bool {
        findUnit(word).map { $0 < limit } ?? false
    }

    /// 读文本时用：在内存里现建。
    public convenience init(entries: [(String, Double, String?)], joiner: String,
                            keyCenters: [Character: CGPoint] = KeyboardLayout.letterCenters) {
        // 自己刚写的数据，读不回来就是程序写错了。
        try! self.init(image: Self.buildLexicon(entries, joiner: joiner), joiner: joiner, keyCenters: keyCenters)
    }

    /// 用打包好的数据，通常是映射的文件。
    package init(image: FlatImage, joiner: String,
                 keyCenters: [Character: CGPoint] = KeyboardLayout.letterCenters) throws {
        lexiconImage = image
        lexicon = try LexiconTables(image)
        self.joiner = joiner
        if !joiner.isEmpty {
            params.lineWeight = 4
            params.endKeyWeight = 0.85
            params.keyHuber = 0.6
        }
        var centers = [CGPoint](repeating: .zero, count: 26)
        for (c, p) in keyCenters {
            if let a = c.asciiValue, a >= 97, a < 123 { centers[Int(a) - 97] = p }
        }
        self.keyCenters = centers
    }

    private static func buildLexicon(_ entries: [(String, Double, String?)], joiner: String) -> FlatImage {
        let total = entries.reduce(0) { $0 + $1.1 }

        // 用轻量孩子链表构树（每个节点仅 ~9 字节，避免 16 MiB 稠密数组峰值），再一次扫描压成 CSR。
        var firstChild: [Int32] = [-1]
        var nextSibling: [Int32] = [-1]
        var edgeLetter: [UInt8] = [0]
        var masks: [UInt32] = [0]
        var tempUnitAt: [Int32] = [-1]

        let estNodes = max(64, entries.count * 2)
        firstChild.reserveCapacity(estNodes)
        nextSibling.reserveCapacity(estNodes)
        edgeLetter.reserveCapacity(estNodes)
        masks.reserveCapacity(estNodes)
        tempUnitAt.reserveCapacity(estNodes)

        var unitCosts: [Double] = [], unitCounts: [Double] = []
        var textBytes: [UInt8] = [], hintBytes: [UInt8] = []
        // hintOffsets[i] == hintOffsets[i + 1] 表示没有提示；整份词表都没有提示时两个数组都空着。
        var textOffsets: [Int32] = [], hintOffsets: [Int32] = []
        unitCosts.reserveCapacity(entries.count)
        if !joiner.isEmpty { unitCounts.reserveCapacity(entries.count) }
        textOffsets.reserveCapacity(entries.count + 1)
        textOffsets.append(0)
        textBytes.reserveCapacity(entries.count * 7)

        var anyHint = false
        for e in entries where e.2 != nil { anyHint = true; break }
        if anyHint {
            hintOffsets.reserveCapacity(entries.count + 1)
            hintOffsets.append(0)
            hintBytes.reserveCapacity(entries.count * 12)
        }

        for (text, count, hint) in entries {
            let utf8 = text.utf8
            guard !utf8.isEmpty else { continue }
            var valid = true
            for b in utf8 {
                if b < 97 || b >= 123 { valid = false; break }
            }
            guard valid else { continue }
            var node = 0
            for b in utf8 {
                let l = b &- 97
                let bit: UInt32 = 1 << l
                if masks[node] & bit != 0 {
                    var c = Int(firstChild[node])
                    while edgeLetter[c] != l { c = Int(nextSibling[c]) }
                    node = c
                } else {
                    let n = firstChild.count
                    firstChild.append(-1)
                    nextSibling.append(firstChild[node])
                    edgeLetter.append(l)
                    masks.append(0)
                    tempUnitAt.append(-1)
                    firstChild[node] = Int32(n)
                    masks[node] |= bit
                    node = n
                }
            }
            guard tempUnitAt[node] < 0 else { continue }
            let uid = unitCosts.count
            tempUnitAt[node] = Int32(uid)
            unitCosts.append(-log(count / total))
            if !joiner.isEmpty { unitCounts.append(count) }
            textBytes.append(contentsOf: utf8)
            textOffsets.append(Int32(textBytes.count))
            if anyHint {
                if let h = hint { hintBytes.append(contentsOf: h.utf8) }
                hintOffsets.append(Int32(hintBytes.count))
            }
        }

        // 压成 CSR：每个节点的子节点按 a–z 升序连续存放。
        let nodeCount = firstChild.count
        var base = [Int32](repeating: 0, count: nodeCount)
        var packed = [Int32](repeating: 0, count: max(0, nodeCount - 1))
        var cursor = 0
        var tmpChildren = [Int32](repeating: 0, count: 26)
        for node in 0..<nodeCount {
            base[node] = Int32(cursor)
            var m = masks[node]
            if m == 0 { continue }
            var c = Int(firstChild[node])
            while c >= 0 {
                tmpChildren[Int(edgeLetter[c])] = Int32(c)
                c = Int(nextSibling[c])
            }
            while m != 0 {
                let l = m.trailingZeroBitCount
                m &= m &- 1
                packed[cursor] = tmpChildren[l]
                cursor += 1
            }
        }
        return FlatImage(kind: .lexicon, arrays: [
            FlatArray(masks), FlatArray(base), FlatArray(packed), FlatArray(tempUnitAt), FlatArray(unitCosts), FlatArray(unitCounts),
            FlatArray(textBytes), FlatArray(textOffsets), FlatArray(hintBytes), FlatArray(hintOffsets)])
    }

    @inline(__always)
    private func baseChild(of node: Int, letter l: Int) -> Int {
        guard node < childMasks.count else { return -1 }
        let m = childMasks[node]
        let bit: UInt32 = 1 << l
        guard m & bit != 0 else { return -1 }
        let offset = (m & (bit &- 1)).nonzeroBitCount
        return Int(packedChildren[Int(childBase[node]) + offset])
    }

    /// 通过前缀树查找词的编号（替代原 unitIndex: [String: Int]，省 ~8–10 MiB 内存）。
    @inline(__always)
    private func findUnit(_ word: String) -> Int? {
        var node = 0
        let utf8 = word.utf8
        guard !utf8.isEmpty else { return nil }
        for b in utf8 {
            if b < 97 || b >= 123 { return nil }
            let l = Int(b &- 97)
            let m = childMasks[node]
            let bit: UInt32 = 1 << l
            guard m & bit != 0 else { return nil }
            let offset = (m & (bit &- 1)).nonzeroBitCount
            node = Int(packedChildren[Int(childBase[node]) + offset])
        }
        let u = Int(unitAt[node])
        return u >= 0 ? u : nil
    }

    @inline(__always)
    private func unitText(_ id: Int) -> String {
        let s = Int(lexicon.textOffsets[id]), e = Int(lexicon.textOffsets[id + 1])
        return String(decoding: lexicon.textBytes[s..<e], as: UTF8.self)
    }

    @inline(__always)
    private func unitHint(_ id: Int) -> String? {
        guard !lexicon.hintOffsets.isEmpty else { return nil }
        let s = Int(lexicon.hintOffsets[id]), e = Int(lexicon.hintOffsets[id + 1])
        guard e > s else { return nil }
        return String(decoding: lexicon.hintBytes[s..<e], as: UTF8.self)
    }

    public func setBigrams(_ pairs: [(String, String, Double)]) {
        let unitCounts = lexicon.unitCounts
        var raw: [(a: Int32, b: Int32, cost: Double)] = []
        raw.reserveCapacity(pairs.count)
        let haveCounts = !unitCounts.isEmpty
        for (a, b, c) in pairs {
            guard let i = findUnit(a), let j = findUnit(b), haveCounts, unitCounts[i] > 0 else { continue }
            let p = min(1, c / unitCounts[i])
            raw.append((Int32(i), Int32(j), -log(p)))
        }
        guard !raw.isEmpty else { bigrams = nil; bigramImage = nil; return }
        // 自己刚写的数据，读不回来就是程序写错了。
        try! setBigrams(image: buildBigrams(raw))
    }

    /// 用打包好的二元组。不是按这份词表算的、或者坏了时抛出，已装的保持不变。
    package func setBigrams(image: FlatImage) throws {
        bigrams = try BigramTables(image, lexicon: lexiconImage, units: unitCount)
        bigramImage = image
    }

    private func buildBigrams(_ raw: [(a: Int32, b: Int32, cost: Double)]) -> FlatImage {
        let uCount = unitCosts.count
        // 按 (a, b) 排序；若存在重复词对则保留最后一条（与原字典语义一致）。
        var indexed = raw.indices.map { (key: Int64(raw[$0].a) << 32 | Int64(raw[$0].b), idx: $0) }
        indexed.sort { $0.key < $1.key || ($0.key == $1.key && $0.idx < $1.idx) }

        var offsets = [Int32](repeating: 0, count: uCount + 1)
        var targets: [Int32] = []
        var costs: [Double] = []
        targets.reserveCapacity(raw.count)
        costs.reserveCapacity(raw.count)

        var k = 0
        while k < indexed.count {
            var end = k
            while end + 1 < indexed.count && indexed[end + 1].key == indexed[k].key { end += 1 }
            let item = raw[indexed[end].idx]
            offsets[Int(item.a) + 1] += 1
            targets.append(item.b)
            costs.append(item.cost)
            k = end + 1
        }
        for i in 1...uCount { offsets[i] += offsets[i - 1] }

        // 构造扁平 followers CSR（每个词最多前 8 个后继，按 cost 升序、目标 id 升序）。
        var fOffsets = [Int32](repeating: 0, count: uCount + 1)
        var fIds: [Int32] = []
        fIds.reserveCapacity(min(targets.count, uCount * 4))
        var top: [(Int32, Double)] = []
        top.reserveCapacity(9)
        for a in 0..<uCount {
            let lo = Int(offsets[a]), hi = Int(offsets[a + 1])
            if lo < hi {
                top.removeAll(keepingCapacity: true)
                for idx in lo..<hi {
                    let b = targets[idx], cost = costs[idx]
                    if top.count < 8 || cost < top[top.count - 1].1 || (cost == top[top.count - 1].1 && b < top[top.count - 1].0) {
                        var pos = top.count
                        while pos > 0 && (cost < top[pos - 1].1 || (cost == top[pos - 1].1 && b < top[pos - 1].0)) {
                            pos -= 1
                        }
                        if top.count == 8 { top.removeLast() }
                        top.insert((b, cost), at: pos)
                    }
                }
                for item in top { fIds.append(item.0) }
            }
            fOffsets[a + 1] = Int32(fIds.count)
        }
        return FlatImage(kind: .bigrams, owner: lexiconImage.checksum, arrays: [
            FlatArray(offsets), FlatArray(targets), FlatArray(costs), FlatArray(fOffsets), FlatArray(fIds)])
    }

    @inline(__always)
    private func lookupBigram(_ prev: Int, _ next: Int) -> Double? {
        guard let bigrams, prev < bigrams.offsets.count - 1 else { return nil }
        var lo = Int(bigrams.offsets[prev])
        var hi = Int(bigrams.offsets[prev + 1])
        let target = Int32(next)
        while lo < hi {
            let mid = (lo + hi) >> 1
            let v = bigrams.targets[mid]
            if v == target { return bigrams.costs[mid] }
            if v < target { lo = mid + 1 } else { hi = mid }
        }
        return nil
    }

    public func nextWords(after word: String, limit: Int = 3) -> [String] {
        nextWords(after: word, limit: limit, userLexicon: nil)
    }

    public func nextWords(after word: String, limit: Int = 3, userLexicon: UserLexicon?) -> [String] {
        guard limit > 0 else { return [] }
        let previous = word.lowercased()
        let previousID = findUnit(previous)
        var corpus: [Int] = []
        if let bigrams, let pid = previousID {
            let lo = Int(bigrams.followerOffsets[pid]), hi = Int(bigrams.followerOffsets[pid + 1])
            corpus.reserveCapacity(hi - lo)
            for idx in lo..<hi { corpus.append(Int(bigrams.followerIds[idx])) }
        }
        let learned = joiner.isEmpty ? [:] : userLexicon?.followers(after: previous) ?? [:]
        guard learned.values.contains(where: { $0 >= Self.minPairConfirmations }) else {
            return corpus.prefix(limit).map { unitText($0) }
        }

        func probability(_ next: Int) -> Double {
            guard let previousID, let cost = lookupBigram(previousID, next) else { return 0 }
            return exp(-cost)
        }
        var scores = Dictionary(uniqueKeysWithValues: corpus.map { (unitText($0), probability($0)) })
        for (next, count) in learned where count >= Self.minPairConfirmations {
            let base = findUnit(next).map(probability) ?? 0
            scores[next] = base + Self.pairPredictionBoost * Double(count)
        }
        return scores.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            let a = findUnit($0.key) ?? Int.max, b = findUnit($1.key) ?? Int.max
            return a == b ? $0.key < $1.key : a < b
        }.prefix(limit).map(\.key)
    }

    private static func pairKey(_ previous: Int, _ next: Int) -> Int64 {
        Int64(previous) << 32 | Int64(next)
    }

    /// 内联存储已完成的单元编号（最多 4 个，零堆分配、零 ARC 开销）。
    /// 一条路径上的单元，最多 capacity 个，存在结构体里（不在堆上分配）。params.maxUnits 超过它时按它截断。
    private struct InlineUnits: Hashable {
        static let capacity = 4
        var u0: Int32 = 0
        var u1: Int32 = 0
        var u2: Int32 = 0
        var u3: Int32 = 0
        var count: UInt8 = 0

        @inline(__always) var isEmpty: Bool { count == 0 }
        @inline(__always) var last: Int? {
            switch count {
            case 0: return nil
            case 1: return Int(u0)
            case 2: return Int(u1)
            case 3: return Int(u2)
            default: return Int(u3)
            }
        }
        @inline(__always) func contains(_ u: Int) -> Bool {
            let t = Int32(u)
            if count > 0 && u0 == t { return true }
            if count > 1 && u1 == t { return true }
            if count > 2 && u2 == t { return true }
            if count > 3 && u3 == t { return true }
            return false
        }
        // 拼音按段数平均，重复单元只贡献一次。前缀已经加过分，只补均值的差额。
        @inline(__always) func bonusDelta(_ u: Int, bonuses: [Int: Double], average: Bool) -> Double {
            let raw = bonuses[u].map { contains(u) ? 0 : $0 } ?? 0
            guard average, !isEmpty else { return raw }
            // 追加前最多有三个单元，直接取值，不在每条搜索路径上分配数组。
            var previous = bonuses[Int(u0)] ?? 0
            if count > 1, u1 != u0 { previous += bonuses[Int(u1)] ?? 0 }
            if count > 2, u2 != u0, u2 != u1 { previous += bonuses[Int(u2)] ?? 0 }
            let n = Double(count)
            return (previous + raw) / (n + 1) - previous / n
        }
        @inline(__always) func appending(_ u: Int) -> InlineUnits {
            var copy = self
            switch count {
            case 0: copy.u0 = Int32(u)
            case 1: copy.u1 = Int32(u)
            case 2: copy.u2 = Int32(u)
            default: copy.u3 = Int32(u)
            }
            copy.count &+= 1
            return copy
        }
        func toArray() -> [Int] {
            switch count {
            case 0: return []
            case 1: return [Int(u0)]
            case 2: return [Int(u0), Int(u1)]
            case 3: return [Int(u0), Int(u1), Int(u2)]
            default: return [Int(u0), Int(u1), Int(u2), Int(u3)]
            }
        }
    }

    private struct State {
        var node: Int32
        var lastKey: UInt8
        var firstFinite: UInt8
        var units: InlineUnits
        var lm: Double
        var row: UnsafePointer<Double>
        var best: Double
        var rank: Double

        @inline(__always)
        init(node: Int, lastKey: Int, firstFinite: Int, units: InlineUnits, lm: Double, row: UnsafePointer<Double>, best: Double) {
            self.node = Int32(node)
            self.lastKey = UInt8(lastKey)
            self.firstFinite = UInt8(firstFinite)
            self.units = units
            self.lm = lm
            self.row = row
            self.best = best
            self.rank = best + lm
        }

        /// 行首连续 8 个格子的总代价都不低于 limit 就跳过，至少留下最后一个点。
        @inline(__always)
        mutating func skipCells(from limit: Double, count n: Int) {
            let cellLimit = limit - lm
            var i = Int(firstFinite)
            while i &+ 8 < n {
                let cells = UnsafeRawPointer(row + i)
                let a = simd_min(cells.loadUnaligned(as: SIMD2<Double>.self), cells.loadUnaligned(fromByteOffset: 16, as: SIMD2<Double>.self))
                let b = simd_min(cells.loadUnaligned(fromByteOffset: 32, as: SIMD2<Double>.self), cells.loadUnaligned(fromByteOffset: 48, as: SIMD2<Double>.self))
                let m = simd_min(a, b)
                if min(m.x, m.y) < cellLimit { break }
                i &+= 8
            }
            firstFinite = UInt8(i)
        }
    }

    /// 识别过程里反复用的可增长缓冲区。用完要调用 free()；元素都是不带引用的简单类型。
    /// 不用 Array：每笔要追加几万次，省掉每次的唯一性和独占访问检查。
    private struct Buffer<Element> {
        private(set) var base: UnsafeMutablePointer<Element>
        private(set) var count = 0
        private var capacity: Int

        init(capacity: Int) {
            self.capacity = max(1, capacity)
            base = .allocate(capacity: self.capacity)
        }

        func free() { base.deallocate() }

        @inline(__always)
        mutating func append(_ element: Element) {
            if count == capacity { grow() }
            (base + count).initialize(to: element)
            count &+= 1
        }

        @inline(never)
        private mutating func grow() {
            let bigger = UnsafeMutablePointer<Element>.allocate(capacity: capacity * 2)
            bigger.moveInitialize(from: base, count: count)
            base.deallocate()
            base = bigger
            capacity *= 2
        }

        @inline(__always) mutating func removeAll() { count = 0 }
    }

    /// 等宽的行，分块分配，地址在 reset 之前不变。用完要调用 free()。
    private struct Rows {
        private let width: Int
        private var blocks = Buffer<UnsafeMutablePointer<Double>>(capacity: 32)
        private var used = 0

        init(width: Int) { self.width = width }

        func free() {
            for i in 0..<blocks.count { blocks.base[i].deallocate() }
            blocks.free()
        }

        @inline(__always)
        mutating func append() -> UnsafeMutablePointer<Double> {
            let block = used >> 7
            if block == blocks.count { blocks.append(.allocate(capacity: 128 * width)) }
            let row = blocks.base[block] + (used & 127) &* width
            used &+= 1
            return row
        }

        @inline(__always) mutating func removeLast() { used &-= 1 }
        @inline(__always) mutating func reset() { used = 0 }
    }

    /// 维护当前层前 capacity 小的 rank 的最大堆，提供精确剪枝阈值。用完要调用 free()。
    private struct TopKThreshold {
        private let heap: UnsafeMutablePointer<Double>
        private var count = 0
        private let capacity: Int
        private(set) var threshold: Double = .infinity

        init(capacity: Int) {
            self.capacity = max(0, capacity)
            heap = .allocate(capacity: self.capacity + 1)
        }

        func free() { heap.deallocate() }

        @inline(__always)
        mutating func reset() {
            count = 0
            threshold = .infinity
        }

        @inline(__always)
        mutating func insert(_ value: Double) {
            if count < capacity {
                // 没满之前阈值是无穷大，用不到堆序，满的那一刻再一次建好。
                heap[count] = value
                count &+= 1
                if count == capacity {
                    var i = count >> 1
                    while i > 0 {
                        i &-= 1
                        sink(heap[i], at: i)
                    }
                    threshold = heap[0]
                }
            } else if value < threshold {
                sink(value, at: 0)
                threshold = heap[0]
            }
        }

        /// 把 value 放进以 hole 为根的子堆。
        @inline(__always)
        private func sink(_ value: Double, at hole: Int) {
            var i = hole
            while true {
                var child = (i << 1) &+ 1
                if child >= count { break }
                if child &+ 1 < count, heap[child &+ 1] > heap[child] { child &+= 1 }
                if heap[child] <= value { break }
                heap[i] = heap[child]
                i = child
            }
            heap[i] = value
        }
    }

    /// 从 next 里按顺序取出 rank < cutoff 的状态写进 beam。超过 width 个时只留 rank 最小的 width 个，
    /// 按 rank 从小到大排，相等的保持原来的先后（这个先后会影响同分候选的次序）。
    /// threshold 是 next 里第 width 小的 rank，不到 width 个时是无穷大。
    private static func select(_ next: Buffer<State>, below cutoff: Double, threshold: Double, width: Int,
                               order: inout [(rank: Double, index: Int32)], into beam: inout Buffer<State>) {
        beam.removeAll()
        var kept = 0
        for i in 0..<next.count where next.base[i].rank < cutoff { kept += 1 }
        if kept <= width {
            for i in 0..<next.count where next.base[i].rank < cutoff { beam.append(next.base[i]) }
            return
        }
        guard width > 0 else { return }
        // 桶排序：先按 rank 的大小分到约等于元素个数的桶里（稳定），再用插入排序理顺桶内。
        var low = Double.infinity, count = 0
        for i in 0..<next.count where next.base[i].rank <= threshold {
            low = min(low, next.base[i].rank)
            count += 1
        }
        let buckets = 1024
        let scale = threshold > low ? Double(buckets - 1) / (threshold - low) : 0
        if order.count < count { order = Array(repeating: (0, 0), count: count * 2) }
        order.withUnsafeMutableBufferPointer { order in
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: buckets + 1) { start in
                start.initialize(repeating: 0)
                @inline(__always) func bucket(_ rank: Double) -> Int { min(buckets - 1, Int((rank - low) * scale)) }
                for i in 0..<next.count where next.base[i].rank <= threshold { start[bucket(next.base[i].rank) + 1] += 1 }
                for b in 1...buckets { start[b] += start[b - 1] }
                for i in 0..<next.count where next.base[i].rank <= threshold {
                    let b = bucket(next.base[i].rank)
                    order[Int(start[b])] = (next.base[i].rank, Int32(i))
                    start[b] += 1
                }
            }
            for i in 1..<max(1, count) {
                let item = order[i]
                var j = i
                while j > 0, order[j - 1].rank > item.rank {
                    order[j] = order[j - 1]
                    j -= 1
                }
                if j != i { order[j] = item }
            }
            for i in 0..<width { beam.append(next.base[Int(order[i].index)]) }
        }
    }

    /// 前缀树各数组的指针，只在 withTrie 里有效。
    private struct Trie {
        let nodeCount: Int
        let masks: UnsafePointer<UInt32>
        let childBase: UnsafePointer<Int32>
        let children: UnsafePointer<Int32>
        let unitAt: UnsafePointer<Int32>
        fileprivate let extended: UnsafeBufferPointer<UInt64>

        /// 个人词库在这个节点上加了子边或词尾，或整个节点就是个人词库加的。绝大多数节点不是，不用去查字典。
        @inline(__always)
        func isExtended(_ node: Int) -> Bool {
            if node >= nodeCount { return true }
            return extended.count > 0 && extended[node >> 6] & (1 << UInt64(node & 63)) != 0
        }
    }

    private func withTrie<R>(learned: LearnedUnits?, _ body: (Trie) -> R) -> R {
        childMasks.withUnsafeBufferPointer { masks in
            childBase.withUnsafeBufferPointer { base in
                packedChildren.withUnsafeBufferPointer { children in
                    unitAt.withUnsafeBufferPointer { units in
                        (learned?.extendedNodes ?? []).withUnsafeBufferPointer { extended in
                            body(Trie(nodeCount: masks.count, masks: masks.baseAddress!, childBase: base.baseAddress!,
                                      children: children.baseAddress!, unitAt: units.baseAddress!, extended: extended))
                        }
                    }
                }
            }
        }
    }

    /// 一笔轨迹对各个键、各条键间连线的代价。用完要调用 free()。
    private struct PathCosts {
        let n: Int
        /// DP 行按 4 个一组推进，最后一组可能越过第 n 个点：每行多留 4 格，对应的键距代价是无穷大，不影响结果。
        let stride: Int
        private let points: [CGPoint]
        private let centers: [CGPoint]
        private let lineScale: Double
        private let backWeight: Double
        /// 第 k 个键从 k * stride 起：每个点离键心的代价。
        let key: UnsafeMutablePointer<Double>
        /// 同样的排列：从这个点到终点的最小键距代价。
        let suffixMin: UnsafeMutablePointer<Double>
        private var slab: Rows
        private let table: UnsafeMutablePointer<UnsafePointer<Double>?>

        init(_ points: [CGPoint], centers: [CGPoint], params p: Params) {
            n = points.count
            stride = n + 4
            self.points = points
            self.centers = centers
            lineScale = p.lineWeight / Double(n)
            backWeight = p.backWeight
            key = .allocate(capacity: 26 * stride)
            key.initialize(repeating: .infinity, count: 26 * stride)
            suffixMin = .allocate(capacity: 26 * stride)
            suffixMin.initialize(repeating: .infinity, count: 26 * stride)
            slab = Rows(width: 2 * stride + 1)
            table = .allocate(capacity: 676)
            table.initialize(repeating: nil, count: 676)
            for k in 0..<26 {
                let c = centers[k], cost = key + k * stride, suffix = suffixMin + k * stride
                for i in 0..<n {
                    let dx = Double(points[i].x - c.x), dy = Double(points[i].y - c.y)
                    let d2 = dx * dx + dy * dy
                    cost[i] = p.keyWeight * d2
                    if p.keyHuber > 0, d2 > p.keyHuber * p.keyHuber {
                        cost[i] = p.keyWeight * p.keyHuber * (2 * d2.squareRoot() - p.keyHuber)
                    }
                }
                // 只有第一个字母能对齐第 0 个点、只有最后一个字母能对齐最后一个点，所以这里改的就是首尾字母的代价。
                if p.startKeyWeight != 1 { cost[0] *= p.startKeyWeight }
                if p.endKeyWeight != 1 { cost[n - 1] *= p.endKeyWeight }
                var m = Double.infinity
                for i in Swift.stride(from: n - 1, through: 0, by: -1) {
                    m = min(m, cost[i])
                    suffix[i] = m
                }
            }
        }

        func free() {
            key.deallocate()
            suffixMin.deallocate()
            slab.free()
            table.deallocate()
        }

        /// 从键 a 到键 b 的连线：前 n + 1 个是到第 i 个点之前的累计偏离代价，从 stride + 1 起是累计往回走的代价。用到时才算。
        @inline(__always)
        mutating func line(from a: Int, to b: Int) -> UnsafePointer<Double> {
            if let known = table[a &* 26 &+ b] { return known }
            return makeLine(from: a, to: b)
        }

        @inline(never)
        private mutating func makeLine(from a: Int, to b: Int) -> UnsafePointer<Double> {
            let pre = slab.append(), back = pre + (stride + 1)
            pre.initialize(repeating: 0, count: 2 * stride + 1)
            let s = centers[a], e = centers[b]
            let len = max(s.distance(to: e), 0.001)
            let ux = Double((e.x - s.x) / len), uy = Double((e.y - s.y) / len)
            var preAcc = 0.0, backAcc = 0.0
            for i in 0..<n {
                preAcc += Double(Geometry.distanceSquared(points[i], segment: s, e))
                pre[i + 1] = lineScale * preAcc
                if i > 0 {
                    let along = Double(points[i].x - points[i - 1].x) * ux + Double(points[i].y - points[i - 1].y) * uy
                    backAcc += max(0, -along)
                    back[i] = backWeight * backAcc
                }
            }
            table[a * 26 + b] = UnsafePointer(pre)
            return UnsafePointer(pre)
        }

        /// 上一个字母 a 的 DP 行推进到字母 b，写进 out，返回这一行的最小值。
        /// 对每个 i：out[i] = min(row[j] - pre[j+1] - back[j], j < i) + pre[i+1] + back[i] + key[i]。
        /// 加减法的顺序和逐点算一样，只有取最小值换了结合顺序，所以结果逐位相同。
        @inline(__always)
        mutating func advance(_ row: UnsafePointer<Double>, firstFinite: Int, from a: Int, to b: Int,
                              into out: UnsafeMutablePointer<Double>) -> Double {
            let entry = line(from: a, to: b)
            let pre = UnsafeRawPointer(entry), back = UnsafeRawPointer(entry + (stride &+ 1))
            let cost = UnsafeRawPointer(key + b &* stride)
            let from = UnsafeRawPointer(row), to = UnsafeMutableRawPointer(out)
            var carry = SIMD2<Double>(repeating: .infinity), best = carry
            var at = (firstFinite &+ 1) &* 8
            let end = n &* 8
            @inline(__always) func load(_ p: UnsafeRawPointer, _ offset: Int) -> SIMD2<Double> {
                p.loadUnaligned(fromByteOffset: offset, as: SIMD2<Double>.self)
            }
            while at < end {
                let c0 = (load(from, at &- 8) - load(pre, at)) - load(back, at &- 8)
                let c1 = (load(from, at &+ 8) - load(pre, at &+ 16)) - load(back, at &+ 8)
                // 组内的前缀最小值，再和前面各组的最小值比。
                let m0 = simd_min(c0, SIMD2(.infinity, c0.x))
                let m1 = simd_min(simd_min(c1, SIMD2(.infinity, c1.x)), SIMD2(repeating: m0.y))
                let v0 = ((simd_min(m0, carry) + load(pre, at &+ 8)) + load(back, at)) + load(cost, at)
                let v1 = ((simd_min(m1, carry) + load(pre, at &+ 24)) + load(back, at &+ 16)) + load(cost, at &+ 16)
                carry = simd_min(carry, SIMD2(repeating: m1.y))
                to.storeBytes(of: v0, toByteOffset: at, as: SIMD2<Double>.self)
                to.storeBytes(of: v1, toByteOffset: at &+ 16, as: SIMD2<Double>.self)
                best = simd_min(best, simd_min(v0, v1))
                at &+= 32
            }
            return min(best.x, best.y)
        }
    }

    /// 束搜索里正在生成的下一层。放在结构体里而不是一组嵌套函数捕获的变量，编译器才不会给每次访问加运行时检查。
    private struct Expansion {
        static let eps = 1e-9
        let trie: Trie
        let learned: LearnedUnits?
        var costs: PathCosts
        var rows: Rows
        var next: Buffer<State>
        var topK: TopKThreshold
        /// 比 bestFinished 差这么多以上的路径不再搜。
        let margin: Double
        var bestFinished = Double.infinity

        /// 把一条路径接上前缀树里 node 的每个子字母。
        @inline(__always)
        mutating func expand(_ node: Int, from s: State, units: InlineUnits, lm: Double) {
            let cutoff = bestFinished + margin, thresholdAtEntry = topK.threshold
            let baseLB = s.best + lm - Self.eps
            if baseLB >= cutoff || baseLB > thresholdAtEntry { return }

            let known = node < trie.nodeCount
            let baseMask = known ? trie.masks[node] : 0
            var mask = baseMask
            if trie.isExtended(node) { mask |= learned!.childMasks[node] ?? 0 }
            var child = known ? Int(trie.childBase[node]) : 0
            let lastKey = Int(s.lastKey), firstFinite = Int(s.firstFinite), start = firstFinite &+ 1
            while mask != 0 {
                let l = mask.trailingZeroBitCount
                mask &= mask &- 1
                let ch: Int
                if baseMask & (1 << UInt32(l)) != 0 {
                    ch = Int(trie.children[child])
                    child &+= 1
                } else {
                    ch = learned!.children[node * 26 + l]!
                }
                if l == lastKey {
                    // 重复字母不推进 DP，行照抄（上一层的行会被覆盖）。
                    // 和进来时的阈值比，不用更新后的：next 里留下几个决定 select 排不排序，会影响同分候选的次序。
                    let rank = s.best + lm
                    if rank >= cutoff || rank > thresholdAtEntry { continue }
                    let out = rows.append()
                    // advance 从 firstFinite 起 4 个一组写，只抄写过的那几组，行尾剩下的补位没有初始化。
                    (out + firstFinite).update(from: s.row + firstFinite, count: (costs.n &- firstFinite &+ 3) & ~3)
                    push(State(node: ch, lastKey: l, firstFinite: firstFinite, units: units, lm: lm, row: out, best: s.best))
                } else if start < costs.n {
                    let lb = s.best + costs.suffixMin[l &* costs.stride &+ start] + lm - Self.eps
                    if lb >= cutoff || lb > topK.threshold { continue }
                    let out = rows.append()
                    let best = costs.advance(s.row, firstFinite: firstFinite, from: lastKey, to: l, into: out)
                    let rank = best + lm
                    if rank >= cutoff || rank > topK.threshold {
                        rows.removeLast()
                        continue
                    }
                    push(State(node: ch, lastKey: l, firstFinite: start, units: units, lm: lm, row: out, best: best))
                }
            }
        }

        @inline(__always)
        private mutating func push(_ state: State) {
            next.append(state)
            topK.insert(state.rank)
        }
    }

    private func compiledLearned(for userLexicon: UserLexicon?, kind: Language.Kind) -> CompiledLearned? {
        guard let userLexicon else { return nil }
        let rev = userLexicon.revision
        learnedLock.lock()
        if let cached = cachedLearned, cached.lexicon === userLexicon, cached.revision == rev {
            learnedLock.unlock()
            return cached.compiled
        }
        learnedLock.unlock()

        let snap = userLexicon.versionedSnapshot(in: kind)
        let compiled = CompiledLearned(words: snap.words, pairs: snap.pairs, base: self, kind: kind)
        learnedLock.lock()
        cachedLearned = LearnedCacheEntry(lexicon: userLexicon, revision: snap.revision, compiled: compiled)
        learnedLock.unlock()
        return compiled
    }

    public func recognize(_ rawInput: [CGPoint], limit: Int = 3, context: String? = nil,
                          times: [Double]? = nil) -> [SwipeCandidate] {
        recognize(rawInput, limit: limit, context: context, times: times, userLexicon: nil)
    }

    public func recognize(_ rawInput: [CGPoint], limit: Int = 3, context: String? = nil,
                          times: [Double]? = nil, userLexicon: UserLexicon?) -> [SwipeCandidate] {
        search(rawInput, limit: limit, context: context, times: times, userLexicon: userLexicon, topOnly: false)
    }

    /// 只要首选（滑动途中的实时首选用），和 `recognize(limit: 1)` 的首选相同，只是少搜不可能赢的路径。
    public func recognizeTop(_ rawInput: [CGPoint], context: String? = nil, times: [Double]? = nil,
                             userLexicon: UserLexicon? = nil) -> SwipeCandidate? {
        search(rawInput, limit: 1, context: context, times: times, userLexicon: userLexicon, topOnly: true).first
    }

    private func search(_ rawInput: [CGPoint], limit: Int, context: String?, times: [Double]?,
                        userLexicon: UserLexicon?, topOnly: Bool) -> [SwipeCandidate] {
        guard rawInput.count >= 2 else { return [] }
        lexiconImage.prefetch()
        bigramImage?.prefetch()
        return decode(rawInput, limit: limit, context: context, times: times, userLexicon: userLexicon, skipFar: true, topOnly: topOnly)
            ?? decode(rawInput, limit: limit, context: context, times: times, userLexicon: userLexicon, skipFar: false, topOnly: topOnly)!
    }

    /// skipFar：跳过 DP 行开头已经超过截止值的格子。它们只会影响总代价同样超过截止值的结果；
    /// 候选太少、要用到那些结果时返回 nil，由调用方改用 skipFar = false 重算，所以两种做法的结果逐位相同。
    ///
    /// topOnly：只保证第一名对。路径的代价只增不减，所以总代价已经超过某个完整结果“加上拐角罚分”之后的路径
    /// 不可能当首选，不再往下搜（平时要留够 margin，给后面几名和拐角重排用）。
    private func decode(_ rawInput: [CGPoint], limit: Int, context: String?, times: [Double]?,
                        userLexicon: UserLexicon?, skipFar: Bool, topOnly: Bool) -> [SwipeCandidate]? {
        let p = params
        assert(p.maxUnits <= InlineUnits.capacity, "maxUnits 超过 InlineUnits.capacity")
        let maxUnits = min(p.maxUnits, InlineUnits.capacity)
        let kind: Language.Kind = joiner.isEmpty ? .pinyin : .english
        let compiled = compiledLearned(for: userLexicon, kind: kind)
        let learned = compiled?.units
        let pairBonuses = compiled?.pairBonuses
        func id(for word: String) -> Int? { findUnit(word) ?? learned?.index[word] }
        let contextUnit = context.flatMap { id(for: $0.lowercased()) }
        let baseUnitCount = unitCosts.count
        let backoffCost = -log(backoff)
        let useCorpusContext = hasBigrams
        let usePersonalContext = !(pairBonuses?.isEmpty ?? true)

        @inline(__always)
        func unigramCost(_ id: Int) -> Double {
            id < baseUnitCount ? unitCosts[id] : -log(1e-6)
        }
        @inline(__always)
        func cost(_ id: Int, after previousUnitInStroke: Int?) -> Double {
            let unigram = unigramCost(id)
            guard let prev = previousUnitInStroke ?? contextUnit, useCorpusContext || usePersonalContext else { return unigram }
            let bonus = usePersonalContext ? pairBonuses?[Self.pairKey(prev, id)] ?? 0 : 0
            if !useCorpusContext, bonus == 0 { return unigram }
            let corpus = useCorpusContext ? (lookupBigram(prev, id) ?? (unigram + backoffCost)) : unigram
            let conditional = corpus - bonus
            guard previousUnitInStroke == nil else { return conditional }
            let weight = Self.previousStrokeContextWeight
            return (1 - weight) * unigram + weight * conditional
        }
        @inline(__always)
        func canJoin(_ id: Int) -> Bool {
            id < p.phraseVocab || id >= baseUnitCount
        }

        let length = Double(Geometry.pathLength(rawInput))
        let n = p.samplesPerKey > 0
            ? min(p.maxSamples, max(p.minSamples, Int(min(length * p.samplesPerKey, Double(p.maxSamples))) + 1))
            : p.minSamples
        let pts = Geometry.resample(rawInput, count: n)

        func textOf(_ id: Int) -> String {
            id < baseUnitCount ? unitText(id) : learned!.words[id - baseUnitCount]
        }
        let corners = p.cornerWeight > 0
            ? Self.corners(rawInput, spacing: p.cornerSpacing, window: p.cornerWindow, angle: p.cornerAngle) : []
        /// 拐角对不上字母的加罚（已乘 cornerWeight）。
        func cornerPenalty(_ units: InlineUnits) -> Double {
            guard !corners.isEmpty else { return 0 }
            var letters: [CGPoint] = []
            for u in units.toArray() {
                for b in textOf(u).utf8 where b >= 97 && b < 123 { letters.append(keyCenters[Int(b) - 97]) }
            }
            guard !letters.isEmpty else { return 0 }
            func cost(_ c: CGPoint, _ l: CGPoint) -> Double { max(0, Double(c.distance(to: l)) - p.cornerSlack) }
            // 拐角按轨迹上的先后对字母，不能往回对，几个拐角可以对同一个字母。
            // best[j]：处理到当前拐角、当前拐角对第 j 个字母时的最小代价。
            var best = letters.map { cost(corners[0], $0) }
            for c in corners.dropFirst() {
                var run = Double.infinity
                for j in letters.indices {
                    run = min(run, best[j])
                    best[j] = run + cost(c, letters[j])
                }
            }
            return p.cornerWeight * best.min()!
        }

        // 停顿加罚（默认关）也在搜完之后，算不进界线，打开时按平时的 margin 搜。
        let tight = topOnly && p.pauseWeight == 0
        let margin = tight ? learnedSlack(compiled, hasContext: contextUnit != nil) : 25.0
        // 每接一个单元，语言代价最多因个人词库降低这么多（语料给的代价都不小于 0）。
        let maxDrop = (compiled?.units?.maxBonus ?? 0) + p.freqWeight * (compiled?.maxPairBonus ?? 0)
            + max(0, -p.wordPenalty) + max(0, -p.freqWeight * backoffCost)
        let farMargin = skipFar && p.freqWeight >= 0 ? margin + Double(maxUnits) * maxDrop + Expansion.eps : .infinity

        var finished: [(units: InlineUnits, score: Double)] = []
        /// 总代价小于它的结果都是准的。
        var exactBelow = Double.infinity
        let average = kind == .pinyin && p.averagePinyinBonus
        withTrie(learned: learned) { trie in
            var search = Expansion(trie: trie, learned: learned,
                                   costs: PathCosts(pts, centers: keyCenters, params: p),
                                   rows: Rows(width: n + 4), next: Buffer(capacity: p.beamWidth * 4),
                                   topK: TopKThreshold(capacity: p.beamWidth), margin: margin)
            var currentRows = Rows(width: n + 4)
            var beam = Buffer<State>(capacity: p.beamWidth)
            var order: [(rank: Double, index: Int32)] = []
            defer {
                search.costs.free(); search.rows.free(); search.next.free(); search.topK.free()
                currentRows.free(); beam.free()
            }

            // 层 0：第一个字母对齐起点。
            let start = pts[0], startR2 = Double(p.startRadius * p.startRadius)
            for k in 0..<26 {
                let baseCh = baseChild(of: 0, letter: k)
                let ch = baseCh >= 0 ? baseCh : (learned?.children[k] ?? -1)
                let dx = Double(start.x - keyCenters[k].x), dy = Double(start.y - keyCenters[k].y)
                guard ch >= 0, dx * dx + dy * dy < startR2 else { continue }
                let row = currentRows.append()
                row.update(repeating: .infinity, count: search.costs.stride)
                row[0] = search.costs.key[k * search.costs.stride]
                beam.append(State(node: ch, lastKey: k, firstFinite: 0, units: InlineUnits(), lm: 0, row: row, best: row[0]))
            }

            while beam.count > 0 {
                search.topK.reset()
                for i in 0..<beam.count {
                    var s = beam.base[i]
                    s.skipCells(from: search.bestFinished + farMargin, count: n)
                    let node = Int(s.node)
                    var u = node < trie.nodeCount ? Int(trie.unitAt[node]) : -1
                    if u < 0, trie.isExtended(node) { u = learned!.terminal[node] ?? -1 }
                    if u >= 0, s.units.isEmpty || canJoin(u) {
                        let bonus = learned.map { s.units.bonusDelta(u, bonuses: $0.bonus, average: average) } ?? 0
                        let lm = s.lm + p.freqWeight * cost(u, after: s.units.last) - bonus
                            + (s.units.isEmpty ? 0 : p.wordPenalty)
                        let end = s.row[n - 1]
                        if end < .infinity {
                            let total = end + lm
                            if !tight {
                                finished.append((s.units.appending(u), total))
                                if total < search.bestFinished { search.bestFinished = total }
                            } else if total < search.bestFinished + margin {
                                let units = s.units.appending(u)
                                finished.append((units, total))
                                search.bestFinished = min(search.bestFinished, total + cornerPenalty(units))
                            }
                        }
                        if Int(s.units.count) + 1 < maxUnits, canJoin(u) {
                            search.expand(0, from: s, units: s.units.appending(u), lm: lm)
                        }
                    }
                    search.expand(node, from: s, units: s.units, lm: s.lm)
                }
                Self.select(search.next, below: search.bestFinished + margin, threshold: search.topK.threshold,
                            width: p.beamWidth, order: &order, into: &beam)
                search.next.removeAll()
                swap(&currentRows, &search.rows)
                search.rows.reset()
            }
            if farMargin < .infinity { exactBelow = search.bestFinished + margin - Expansion.eps }
        }

        finished.sort { $0.score < $1.score }
        func hintOf(_ id: Int) -> String? {
            id < baseUnitCount ? unitHint(id) : nil
        }

        /// 单元不全相同的前 count 个结果。要用到不一定准的结果时返回 nil。
        func firstDistinct(_ count: Int) -> [(units: InlineUnits, score: Double)]? {
            var seen = Set<InlineUnits>()
            var top: [(units: InlineUnits, score: Double)] = []
            for f in finished {
                guard f.score < exactBelow else {
                    if tight { break }  // 超过界线的当不了首选，不用重算
                    return nil
                }
                guard seen.insert(f.units).inserted else { continue }
                top.append(f)
                if top.count == count { break }
            }
            return top
        }

        // 拐角重排：只看前 rerankCount 个不同的候选，按拐角对不上字母的程度加罚后重新排序。
        if !corners.isEmpty {
            guard let top = firstDistinct(p.rerankCount) else { return nil }
            exactBelow = .infinity
            finished = top.map { ($0.units, $0.score + cornerPenalty($0.units)) }.sorted { $0.score < $1.score }
        }

        if p.pauseWeight > 0, let times, times.count == rawInput.count {
            let stops = Self.pauses(rawInput, times: times)
            if !stops.isEmpty {
                guard let top = firstDistinct(30) else { return nil }
                exactBelow = .infinity
                finished = top.map { f in
                    let letters = f.units.toArray().flatMap { textOf($0).utf8.map { Int($0) - 97 } }.filter { $0 >= 0 && $0 < 26 }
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
            guard f.score < exactBelow else { return nil }
            let ids = f.units.toArray()
            let parts = ids.map(textOf)
            let text = parts.joined(separator: joiner)
            guard seen.insert(text).inserted else { continue }
            let hints = ids.map { hintOf($0)?.split(separator: "/").first.map(String.init) }
            let hint: String? = hints.allSatisfy({ $0 != nil })
                ? (ids.count == 1 ? hintOf(ids[0]) : hints.compactMap { $0 }.joined())
                : nil
            result.append(SwipeCandidate(text: text, units: parts, hint: hint, score: -f.score))
            if result.count == limit { break }
        }
        return result
    }

    /// 路径还没搜完时，个人词库最多还能让它的总代价降多少（topOnly 剪枝要留的余量）。
    private func learnedSlack(_ compiled: CompiledLearned?, hasContext: Bool) -> Double {
        let eps = 1e-6
        guard let compiled else { return eps }
        let p = params
        let bonuses = compiled.units?.bonus ?? [:]
        let pair = p.freqWeight * (compiled.pairBonuses.values.max() ?? 0)
        // 每个单元的加分先抵掉它自己的词频代价。有二元组时后面的单元代价可能接近 0，第一个单元至少还有不看上下文的那部分。
        func net(_ share: Double) -> Double {
            bonuses.map { id, bonus in
                bonus - p.freqWeight * share * (id < unitCosts.count ? unitCosts[id] : -log(1e-6))
            }.max().map { max(0, $0) } ?? 0
        }
        let weight = Self.previousStrokeContextWeight
        let first = hasContext ? net(1 - weight) + weight * pair : net(1)
        let later = max(0, (hasBigrams ? bonuses.values.max() ?? 0 : net(1)) + pair - p.wordPenalty)
        return eps + first + Double(p.maxUnits - 1) * later
    }

    private final class CompiledLearned {
        let units: LearnedUnits?
        let pairBonuses: [Int64: Double]
        let maxPairBonus: Double

        init(words: [String: Int], pairs: [String: [String: Int]], base: PathDecoder, kind: Language.Kind) {
            let u = words.isEmpty ? nil : LearnedUnits(words, base: base, kind: kind)
            self.units = u
            var bonuses: [Int64: Double] = [:]
            for (previous, followers) in pairs {
                guard let previousID = base.findUnit(previous) ?? u?.index[previous] else { continue }
                for (next, count) in followers where count >= PathDecoder.minPairConfirmations {
                    guard let nextID = base.findUnit(next) ?? u?.index[next] else { continue }
                    bonuses[PathDecoder.pairKey(previousID, nextID)] = PathDecoder.pairContextWeight * log(Double(count))
                }
            }
            self.pairBonuses = bonuses
            self.maxPairBonus = bonuses.values.max() ?? 0
        }
    }

    private struct LearnedUnits {
        var bonus: [Int: Double] = [:]
        /// bonus 里最大的一个。
        var maxBonus = 0.0
        var children: [Int: Int] = [:]
        var childMasks: [Int: UInt32] = [:]
        var terminal: [Int: Int] = [:]
        var index: [String: Int] = [:]
        var words: [String] = []
        /// 按位标出词表原有的节点里哪些多了子边或词尾。没有这样的节点时是空的。
        var extendedNodes: [UInt64] = []

        private mutating func markExtended(_ node: Int, nodeCount: Int) {
            guard node < nodeCount else { return }
            if extendedNodes.isEmpty { extendedNodes = [UInt64](repeating: 0, count: (nodeCount + 63) / 64) }
            extendedNodes[node >> 6] |= 1 << UInt64(node & 63)
        }

        init(_ counts: [String: Int], base: PathDecoder, kind: Language.Kind) {
            var nextNode = base.unitAt.count
            let weight = kind == .english ? 0.18 : 0.65
            for (word, count) in counts.sorted(by: { $0.key < $1.key }) {
                let u: Int
                if let existing = base.findUnit(word) {
                    u = existing
                } else {
                    guard kind == .english, count >= 2 else { continue }
                    u = base.unitCosts.count + words.count
                    words.append(word)
                    index[word] = u
                    var node = 0
                    for letter in word.utf8 {
                        let key = Int(letter) - 97
                        let edge = node * 26 + key
                        let baseCh = base.baseChild(of: node, letter: key)
                        if baseCh >= 0 {
                            node = baseCh
                        } else if let child = children[edge] {
                            node = child
                        } else {
                            children[edge] = nextNode
                            childMasks[node, default: 0] |= 1 << key
                            markExtended(node, nodeCount: base.unitAt.count)
                            node = nextNode
                            nextNode += 1
                        }
                    }
                    terminal[node] = u
                    markExtended(node, nodeCount: base.unitAt.count)
                }
                bonus[u] = weight * log1p(Double(count))
                maxBonus = max(maxBonus, bonus[u]!)
            }
        }
    }

    /// 评测用：一条候选里语言模型那部分代价（词频或二元组、多词惩罚），不含个人词库。
    /// 候选的总代价是 -score，减去它就是轨迹那部分。
    public func debugLanguageCost(units: [String], context: String?) -> Double? {
        let ids = units.compactMap { findUnit($0) }
        guard ids.count == units.count else { return nil }
        let contextUnit = context.flatMap { findUnit($0.lowercased()) }
        var lm = 0.0
        var previous: Int?
        for (i, u) in ids.enumerated() {
            let unigram = unitCosts[u]
            var c = unigram
            if hasBigrams, let prev = previous ?? contextUnit {
                let conditional = lookupBigram(prev, u) ?? (unigram + -log(backoff))
                c = previous == nil
                    ? (1 - Self.previousStrokeContextWeight) * unigram + Self.previousStrokeContextWeight * conditional
                    : conditional
            }
            lm += params.freqWeight * c + (i == 0 ? 0 : params.wordPenalty)
            previous = u
        }
        return lm
    }

    func pinyinHintIndex(_ spelling: String, title: String) -> Int? {
        guard joiner.isEmpty, let id = findUnit(spelling), let hint = unitHint(id) else { return nil }
        return hint.split(separator: "/").firstIndex(of: Substring(title))
    }

    public func learningUnits(for label: String, units: [String]? = nil) -> [String] {
        if let units, !units.isEmpty {
            if joiner.isEmpty, units.count > 1 {
                let joined = units.joined().lowercased()
                if findUnit(joined) != nil { return [joined] }
            }
            return units
        }
        let text = label.lowercased()
        if !joiner.isEmpty { return text.split(separator: " ").map(String.init) }
        guard UserLexicon.isUnit(text) else { return [] }
        if findUnit(text) != nil { return [text] }
        let letters = Array(text)
        var best = [[String]?](repeating: nil, count: letters.count + 1)
        best[0] = []
        for end in 1...letters.count {
            for start in 0..<end {
                guard let prefix = best[start], prefix.count < params.maxUnits,
                      best[end].map({ prefix.count + 1 < $0.count }) ?? true else { continue }
                let part = String(letters[start..<end])
                if findUnit(part) != nil { best[end] = prefix + [part] }
            }
        }
        return best[letters.count] ?? []
    }
}

extension PathDecoder {
    /// 轨迹上方向明显改变的点：按 spacing 键宽重采样，每点比较前后各 window 个点的方向，
    /// 转角不小于 angle 度的连续一段取转角最大的点。离两端不到 window 个点的地方不算。
    static func corners(_ pts: [CGPoint], spacing: Double, window k: Int, angle: Double) -> [CGPoint] {
        let length = Double(Geometry.pathLength(pts))
        guard length >= 1, spacing > 0, k > 0 else { return [] }
        let n = max(8, Int(length / spacing))
        guard n > 2 * k else { return [] }
        let r = Geometry.resample(pts, count: n)
        let threshold = angle * .pi / 180
        var turn = [Double](repeating: 0, count: n)
        for i in k..<(n - k) {
            let ax = Double(r[i].x - r[i - k].x), ay = Double(r[i].y - r[i - k].y)
            let bx = Double(r[i + k].x - r[i].x), by = Double(r[i + k].y - r[i].y)
            let na = (ax * ax + ay * ay).squareRoot(), nb = (bx * bx + by * by).squareRoot()
            guard na > 1e-6, nb > 1e-6 else { continue }
            turn[i] = acos(max(-1, min(1, (ax * bx + ay * by) / (na * nb))))
        }
        var out: [CGPoint] = []
        var i = k
        while i < n - k {
            guard turn[i] >= threshold else { i += 1; continue }
            var j = i, m = i
            while j + 1 < n - k, turn[j + 1] >= threshold {
                j += 1
                if turn[j] > turn[m] { m = j }
            }
            out.append(r[m])
            i = j + 1
        }
        return out
    }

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

extension SwipeRecognizer: StrokeRecognizer {
    public func recognize(_ points: [CGPoint], limit: Int, context: String?, times: [Double]?) -> [SwipeCandidate] {
        let found: [Candidate] = recognize(points, limit: limit)
        return found.map { SwipeCandidate(text: $0.word, units: [$0.word], hint: nil, score: $0.score) }
    }
}

extension PathDecoder {
    /// 词表读不到时返回 nil，坏了时抛出；英文带上二元组。
    public static func load(_ name: String, withBigrams: Bool = true) throws -> PathDecoder? {
        let d: PathDecoder
        do { d = try Lexicon.loadDecoder(named: name) }
        catch Lexicon.ResourceError.missing { return nil }
        if withBigrams, name == "words-en" {
            do { try Lexicon.installBigrams(named: "bigrams-en", into: d) }
            catch Lexicon.ResourceError.missing { }
        }
        return d
    }
}
