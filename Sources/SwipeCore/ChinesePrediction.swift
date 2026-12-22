import Foundation

/// Counts in the source files are encoded as [word, frequency] in rank order.
struct ChineseCount: Decodable {
    let word: String
    let count: Int

    init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        word = try row.decode(String.self)
        count = try row.decode(Int.self)
        guard !word.isEmpty, count >= 0, row.isAtEnd else { throw CocoaError(.fileReadCorruptFile) }
    }
}

typealias ChineseTable = [String: [ChineseCount]]

/// Read-only, bounded to the current input context. Never learns from typed text.
package struct ChinesePrediction {
    private let documents: [[String]]
    private let tables: [ChineseTable]
    private var df: [String: Int] = [:]
    private var positions: [String: [(Int, Int)]] = [:]
    private var prefixes: [String: [String]] = [:]
    private var recent = Array(repeating: [String: [String]](), count: 3)
    private let averageLength: Double
    private let maxLength: Int

    var hasQQ: Bool { tables.count == 2 }

    package static func load() throws -> ChinesePrediction {
        try load(directory: DirectChinese.resourceDirectory(), includeQQ: true)
    }

    static func load(directory: URL, includeQQ: Bool) throws -> ChinesePrediction {
        func read<T: Decodable>(_ file: String) throws -> T {
            let url = directory.appendingPathComponent(file + ".json")
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        }
        let phrases: [[String]] = try read("phrases")
        var tables: [ChineseTable] = [try read("t2ranking")]
        if includeQQ, let qq: ChineseTable = try? read("qbqtc"), !qq.isEmpty { tables.append(qq) }
        guard !phrases.isEmpty, phrases.allSatisfy({ !$0.isEmpty }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ChinesePrediction(documents: phrases, tables: tables)
    }

    init(documents: [[String]], tables: [ChineseTable]) {
        self.documents = documents
        self.tables = tables
        averageLength = Double(documents.joined().count) / Double(documents.count)
        maxLength = documents.joined().map(\.count).max() ?? 1
        for (id, doc) in documents.enumerated() {
            for word in Set(doc) { df[word, default: 0] += 1 }
            for i in doc.indices.dropFirst() {
                positions[doc[i-1], default: []].append((id, i))
                prefixes[doc[..<i].joined(), default: []].append(doc[i])
                for n in 1...min(i, 3) {
                    recent[n-1][doc[(i-n)..<i].joined(), default: []].append(doc[i])
                }
            }
        }
    }

    private func segment(_ text: String) -> [String] {
        let chars = Array(text)
        var best = [(cost: 0, words: [String]())]
        for end in 1...chars.count {
            var pick = (cost: Int.max, words: [String]())
            for start in max(0, end-maxLength)..<end {
                let token = String(chars[start..<end])
                let known = df[token] != nil
                if !known && end-start > 1 { continue }
                let cost = best[start].cost + (known ? 1 : 4)
                if cost < pick.cost { pick = (cost, best[start].words + [token]) }
            }
            best.append(pick)
        }
        return best[chars.count].words
    }

    // Ordered BM25. Only words to the left of the match can explain the prefix.
    private func retrieve(_ words: [String]) -> [(String, Double)] {
        guard words.count >= 2, let last = words.last else { return [] }
        var hits: [(String, Double)] = []
        for (id, end) in positions[last] ?? [] where end > 1 {
            let doc = documents[id]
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
                let freq = Double(df[word] ?? 0)
                let idf = log(1 + (Double(documents.count) - freq + 0.5) / (freq + 0.5))
                score += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * Double(doc.count) / averageLength))
            }
            let gaps = end - 1 + words.count - 1 - 2 * anchors.count
            hits.append((doc[end], score * score / Double(1 + max(0, gaps))))
        }
        return hits
    }

    /// Stable tie order follows the source phrases, never Dictionary iteration order.
    package func predict(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let words = segment(text)
        var votes: [String: Double] = [:], order: [String] = []
        func add(_ word: String, _ amount: Double) {
            if votes[word] == nil { order.append(word) }
            votes[word, default: 0] += amount
        }
        func route(_ pool: [String]?, _ weight: Double) {
            guard let pool else { return }
            for word in pool { add(word, weight / Double(pool.count)) }
        }
        for n in 1...min(3, words.count) {
            route(recent[n-1][words.suffix(n).joined()], Double(1 << (n-1)))
        }
        route(prefixes[text], 5)
        let adjacent = words.count >= 2 && recent[1][words.suffix(2).joined()] != nil
        let first = adjacent ? order.filter { !words.contains($0) }.max { votes[$0]! < votes[$1]! } : nil
        let hits = retrieve(words)
        let sum = hits.reduce(0) { $0 + $1.1 }
        for (word, score) in hits { add(word, 1.6 * score / sum) }
        if let first { votes[first] = (votes.values.max() ?? 0) + 0.000001 }
        order = order.filter { !words.contains($0) }.sorted { votes[$0]! > votes[$1]! }
        let protected = order.first
        for (i, word) in order.enumerated() { votes[word] = 1 / (1 + 0.59 * Double(i)) }

        // Each corpus votes at its longest matching suffix. Never displace an existing first choice.
        var evidence: [String: Double] = [:]
        for table in tables {
            for n in stride(from: min(text.count, 7), through: 1, by: -1) {
                guard let matches = table[String(text.suffix(n))] else { continue }
                let weight = n == 1 ? 0.32 : min(2, Double(n) / 2)
                for entry in matches where !text.contains(entry.word) {
                    if votes[entry.word] == nil { add(entry.word, 0) }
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
