import Foundation

/// Read-only, bounded to the current input context. Never learns from typed text.
package struct ChinesePrediction {
    let phrases: ChinesePhrases
    private let tables: [ChineseTable]
    /// 语料搭配和词的边界。缺了或坏了就退回 votes。
    private let context: (table: ChineseTable, lexicon: ChineseTable)?

    var hasQQ: Bool { tables.count == 2 }
    /// 搭配表可用，没有退回旧排序。
    package var usesContext: Bool { context != nil }

    package static func load() throws -> ChinesePrediction {
        try load(directory: DirectChinese.resourceDirectory())
    }

    package static func load(directory: URL, includeQQ: Bool = true) throws -> ChinesePrediction {
        let phrases = try ChineseLists.load("phrases", from: directory)
        var tables = [try ChineseTable.load("t2ranking", from: directory)]
        if includeQQ, let qq = try? ChineseTable.load("qbqtc", from: directory), !qq.isEmpty { tables.append(qq) }
        guard !phrases.isEmpty, phrases.allSatisfy({ !$0.isEmpty }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var context: (ChineseTable, ChineseTable)?
        if let table = try? ChineseTable.load("context", from: directory), !table.isEmpty,
           let lexicon = try? ChineseTable.load("words", from: directory), !lexicon.isEmpty { context = (table, lexicon) }
        return ChinesePrediction(documents: phrases, tables: tables, context: context)
    }

    /// 只有几条短语、没有语料的小模型，给检查用。
    package init(phrases: [[String]]) { self.init(documents: phrases, tables: []) }

    init(documents: [[String]], tables: [ChineseTable], context: (ChineseTable, ChineseTable)? = nil) {
        phrases = ChinesePhrases(documents)
        self.tables = tables
        self.context = context
    }

    func segment(_ text: String) -> [String] {
        let chars = Array(text)
        var best = [(cost: 0, words: [String]())]
        for end in 1...chars.count {
            var pick = (cost: Int.max, words: [String]())
            for start in max(0, end-phrases.maxLength)..<end {
                let token = String(chars[start..<end])
                let known = phrases.id[token] != nil
                if !known && end-start > 1 { continue }
                let cost = best[start].cost + (known ? 1 : 4)
                if cost < pick.cost { pick = (cost, best[start].words + [token]) }
            }
            best.append(pick)
        }
        return best[chars.count].words
    }

    // Ordered BM25. Only words to the left of the match can explain the prefix.
    func retrieve(_ words: [String]) -> [(String, Double)] {
        guard words.count >= 2, let last = words.last else { return [] }
        var hits: [(String, Double)] = []
        for (doc, end) in phrases.occurrences(of: last) where end > 1 {
            let anchors = words.dropLast().filter { $0 != last && doc.contains($0) }
            guard !anchors.isEmpty else { continue }
            var left = doc[..<(end-1)]
            guard anchors.allSatisfy({ word in
                guard let j = left.firstIndex(of: word) else { return false }
                left = left[(j+1)...]
                return true
            }) else { continue }
            var score = 0.0, seen = Set<String>()
            for word in anchors + [last] where seen.insert(word).inserted {
                let tf = Double(doc.filter { $0 == word }.count)
                let freq = Double(phrases.id[word].map { phrases.df[$0] } ?? 0)
                let idf = log(1 + (Double(phrases.count) - freq + 0.5) / (freq + 0.5))
                score += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * Double(doc.count) / phrases.averageLength))
            }
            let gaps = end - 1 + words.count - 1 - 2 * anchors.count
            hits.append((doc[end], score * score / Double(1 + max(0, gaps))))
        }
        return hits
    }

    /// 手编短语的排序，第一项就是原版一直保护的首选。同分时按短语出现的先后，不受字典遍历顺序影响。
    func phraseOrder(_ words: [String], _ text: String) -> [String] {
        var votes: [String: Double] = [:], order: [String] = []
        func add(_ word: String, _ amount: Double) {
            if votes[word] == nil { order.append(word) }
            votes[word, default: 0] += amount
        }
        func route(_ pool: [String], _ weight: Double) {
            for word in pool { add(word, weight / Double(pool.count)) }
        }
        var adjacent = false
        for n in 1...min(3, words.count) {
            let pool = phrases.following(words.suffix(n).joined(), words: n)
            if n == 2 { adjacent = !pool.isEmpty }
            route(pool, Double(1 << (n-1)))
        }
        route(phrases.following(text, words: nil), 5)
        let first = adjacent ? order.filter { !words.contains($0) }.max { votes[$0]! < votes[$1]! } : nil
        let hits = retrieve(words)
        let sum = hits.reduce(0) { $0 + $1.1 }
        for (word, score) in hits { add(word, 1.6 * score / sum) }
        if let first { votes[first] = (votes.values.max() ?? 0) + 0.000001 }
        return order.filter { !words.contains($0) }.sorted { votes[$0]! > votes[$1]! }
    }

    package func predict(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        if let context { return blended(text, context: context.table, lexicon: context.lexicon) }
        return votes(text)
    }

    /// 没有搭配表时用的旧排序。Stable tie order follows the source phrases, never Dictionary iteration order.
    func votes(_ text: String) -> [String] {
        var order = phraseOrder(segment(text), text)
        let protected = order.first
        var votes: [String: Double] = [:]
        for (i, word) in order.enumerated() { votes[word] = 1 / (1 + 0.59 * Double(i)) }

        // Each corpus votes at its longest matching suffix. Never displace an existing first choice.
        var evidence: [String: Double] = [:]
        for table in tables {
            for n in stride(from: min(text.count, 7), through: 1, by: -1) {
                guard let matches = table.entries(String(text.suffix(n))) else { continue }
                let weight = n == 1 ? 0.32 : min(2, Double(n) / 2)
                for entry in matches where !text.contains(entry.word) {
                    if votes[entry.word] == nil { order.append(entry.word); votes[entry.word] = 0 }
                    evidence[entry.word, default: 0] += log2(1 + Double(entry.count)) * weight
                }
                break
            }
        }
        for (word, score) in evidence { votes[word, default: 0] += 0.94 * score / (4 + score) }
        if let protected { votes[protected] = .infinity }
        return Array(order.sorted { votes[$0]! > votes[$1]! }.prefix(24))
    }
}

/// 短语平铺成几个数组。总共两千多个词，查的时候扫一遍只要几十微秒，不值得为每段上文建索引。
struct ChinesePhrases {
    private(set) var id: [String: Int] = [:]
    /// 每个词出现在几条短语里。
    private(set) var df: [Int] = []
    let averageLength: Double
    let maxLength: Int
    var count: Int { first.count - 1 }

    private var words: [String] = []
    /// 所有短语首尾相接的 UTF-8。第 k 个词是 text[start[k]..<start[k+1]]，编号 token[k]。
    private var text: [UInt8] = []
    private var start: [Int32] = [0]
    private var token: [Int32] = []
    /// 每条短语的第一个词是第几个，末尾多一项总数。
    private var first: [Int32] = [0]

    init(_ documents: [[String]]) {
        var lastSeen: [Int] = []
        for (n, document) in documents.enumerated() {
            for word in document {
                let k = id[word] ?? words.count
                if k == words.count { id[word] = k; words.append(word); df.append(0); lastSeen.append(-1) }
                if lastSeen[k] != n { lastSeen[k] = n; df[k] += 1 }
                token.append(Int32(k))
                text += word.utf8
                start.append(Int32(text.count))
            }
            first.append(Int32(token.count))
        }
        averageLength = Double(token.count) / Double(documents.count)
        maxLength = words.map(\.count).max() ?? 1
    }

    /// 上文之后出现过的词，按短语顺序，可以重复。words 是上文占几个词，nil 表示从短语开头算起。
    func following(_ context: String, words n: Int?) -> [String] {
        let key = context.nfcUTF8
        var out: [String] = []
        for d in 0..<count {
            let from = Int(first[d])
            for k in stride(from: from + (n ?? 1), to: Int(first[d + 1]), by: 1) {
                let a = Int(start[n.map { k - $0 } ?? from]), b = Int(start[k])
                if b - a == key.count, text[a..<b].elementsEqual(key) { out.append(words[Int(token[k])]) }
            }
        }
        return out
    }

    /// 后面还有词的每一处出现：整条短语，和下一个词在短语里的位置。
    func occurrences(of word: String) -> [([String], Int)] {
        guard let k = id[word] else { return [] }
        var out: [([String], Int)] = []
        for d in 0..<count {
            let range = Int(first[d])..<Int(first[d + 1])
            for i in range.dropLast() where Int(token[i]) == k {
                out.append((token[range].map { words[Int($0)] }, i + 1 - range.lowerBound))
            }
        }
        return out
    }
}
