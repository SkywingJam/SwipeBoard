import Foundation

/// Only created when independent Chinese is enabled. PathDecoder still recognizes the strokes.
package final class DirectChinese {
    private let dictionary: ChineseTable
    private let extras: [String: [String]]
    private var topics: [String: Int] = [:]
    private var links = Set<String>()
    package let prediction: ChinesePrediction
    package let hasQQ: Bool

    package init(directory: URL, includeQQ: Bool = true) throws {
        func read<T: Decodable>(_ file: String) throws -> T {
            let url = directory.appendingPathComponent(file + ".json")
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        }
        dictionary = try read("rime")
        extras = try read("extras")
        let search: [[String]] = try read("search")
        let phrases: [[String]] = try read("phrases")
        var tables: [ChineseTable] = [try read("t2ranking")]
        if includeQQ, let qq: ChineseTable = try? read("qbqtc"), !qq.isEmpty { tables.append(qq) }
        hasQQ = tables.count == 2
        guard !dictionary.isEmpty, !phrases.isEmpty, phrases.allSatisfy({ !$0.isEmpty }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        prediction = ChinesePrediction(documents: phrases, tables: tables)
        for query in search {
            for word in query { topics[word, default: 0] += 1 }
            for (a, b) in zip(query, query.dropFirst()) { links.insert(a + " " + b) }
        }
    }

    package static func load() throws -> DirectChinese {
        let root = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.resourceURL : Lexicon.sourceDirectory
        guard let root else { throw Lexicon.ResourceError.missing("Chinese") }
        return try DirectChinese(directory: root.appendingPathComponent("Chinese"))
    }

    private struct Choice {
        let text: String
        let tail: String
        let cost: Double
    }

    private func choices(_ py: String, hint: String? = nil) -> [Choice] {
        let entries = dictionary[py] ?? []
        let peak = Double(entries.first?.count ?? 0)
        var result: [Choice] = []
        func append(_ word: String, _ prior: Double) {
            let bonus = min(2.7, log1p(Double(topics[word] ?? 0)) * 1.08)
            result.append(Choice(text: word, tail: word, cost: prior - 0.88 * bonus))
        }
        for (i, entry) in entries.prefix(36).enumerated() {
            append(entry.word, log((peak + 40) / (Double(entry.count) + 40)) * 0.32 + 0.24 * Double(i))
        }
        for word in (hint?.split(separator: "/").map(String.init) ?? []) + (extras[py] ?? []) {
            if !result.contains(where: { $0.text == word }) {
                append(word, result.isEmpty ? 0 : 1.75 + 0.15 * Double(result.count))
            }
        }
        return result
    }

    private func best(_ pool: [Choice]) -> [Choice] {
        var seen = Set<String>()
        var output: [Choice] = []
        for choice in pool.sorted(by: { $0.cost < $1.cost }) where seen.insert(choice.text).inserted {
            output.append(choice)
            if output.count == 36 { break }
        }
        return output
    }

    private func join(_ left: [Choice], _ right: [Choice], penalty: Double = 0) -> [Choice] {
        left.flatMap { a in
            right.map { b in
                let linked = links.contains(a.tail + " " + b.text)
                return Choice(text: a.text + b.text, tail: b.tail,
                              cost: a.cost + b.cost + penalty - (linked ? 3.25 : 0))
            }
        }
    }

    /// Typed Pinyin can span several words. Prefer a whole dictionary entry to splitting it.
    private func spelled(_ py: String) -> [Choice] {
        let direct = choices(py)
        if !direct.isEmpty { return direct }
        let letters = Array(py)
        var beams = [[Choice(text: "", tail: "", cost: 0)]]
        for end in 1...letters.count {
            var pool: [Choice] = []
            for start in max(0, end-16)..<end where !beams[start].isEmpty {
                let words = choices(String(letters[start..<end]))
                if !words.isEmpty { pool += join(Array(beams[start].prefix(6)), words, penalty: 3) }
            }
            beams.append(best(pool))
        }
        return beams[letters.count]
    }

    /// One beam per stroke boundary. Keep different spellings alive for the next stroke.
    func candidates(_ input: [ChineseStroke], previous: String) -> [String] {
        guard !input.isEmpty else { return [] }
        var beams = [[Choice(text: "", tail: previous, cost: 0)]]
        for (i, stroke) in input.enumerated() {
            var words: [Choice] = []
            if let py = stroke.typed {
                words = spelled(py)
            } else {
                for (rank, path) in stroke.paths.enumerated() {
                    var group = choices(path.text, hint: path.hint)
                    if path.units.count > 1 && dictionary[path.text] == nil {
                        var parts = [Choice(text: "", tail: "", cost: 0)]
                        for unit in path.units { parts = best(join(parts, Array(choices(unit).prefix(4)))) }
                        group += parts
                    }
                    let gap = max(0, stroke.paths[0].score - path.score)
                    let penalty = 0.65 * Double(rank) + min(5, gap * 0.65)
                    words += group.map { Choice(text: $0.text, tail: $0.tail, cost: $0.cost + penalty) }
                }
            }
            var pool = join(beams[i], best(words))
            if i > 0 {
                for n in 2...min(i+1, 4) {
                    let start = i+1-n
                    let combined = input[start...i].map(\.spelling).joined()
                    pool += join(beams[start], choices(combined), penalty: -1.6 * Double(n-1))
                }
            }
            beams.append(best(pool))
        }
        return beams[input.count].map(\.text)
    }
}

struct ChineseStroke {
    var typed: String?
    var paths: [SwipeCandidate] = []
    var spelling: String { typed ?? paths.first?.text ?? "" }

    /// A very close match to the key centres can otherwise lose to a more common spelling
    /// (e.g. zongyi vs zhongguo). Leave ambiguous paths in native decoder order.
    static func swipe(_ input: [CGPoint], paths: [SwipeCandidate]) -> ChineseStroke {
        guard input.count > 1, paths.count > 1 else { return ChineseStroke(paths: paths) }
        let samples = Geometry.resample(input, count: 28)
        let distances = paths.map { path -> Double in
            let ideal = Geometry.resample(SwipeRecognizer.keyPath(for: path.text), count: samples.count)
            guard ideal.count == samples.count else { return .infinity }
            return zip(samples, ideal).reduce(0.0) { $0 + $1.0.distance(to: $1.1) } / Double(samples.count)
        }
        var ranked = paths
        if let i = distances.indices.min(by: { distances[$0] < distances[$1] }),
           i != 0, distances[i] < 0.24, distances[0] - distances[i] > 0.25 {
            let match = ranked.remove(at: i)
            ranked.insert(match, at: 0)
        }
        return ChineseStroke(paths: ranked)
    }
}

struct ChineseComposition {
    var strokes: [ChineseStroke] = []
    var choices: [String] = []
    var page = 0
    struct Commit {
        let word: String
        let strokes: [ChineseStroke]
        let page: Int
    }
    var history: [Commit] = []
}
