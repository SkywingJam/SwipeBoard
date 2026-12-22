import Foundation

/// Only created when independent Chinese is enabled. PathDecoder still recognizes the strokes.
package final class DirectChinese {
    private let dictionary: ChineseTable
    // 只给末尾未拼完的音节和双字简拼补全。完整拼音仍走原词表。
    private var completions: ChineseTable = [:]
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
        guard !dictionary.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        prediction = try ChinesePrediction.load(directory: directory, includeQQ: includeQQ)
        hasQQ = prediction.hasQQ
        indexShortForms()
        for query in search {
            for word in query { topics[word, default: 0] += 1 }
            for (a, b) in zip(query, query.dropFirst()) { links.insert(a + " " + b) }
        }
    }

    package static func load() throws -> DirectChinese {
        try DirectChinese(directory: resourceDirectory())
    }

    static func resourceDirectory() throws -> URL {
        let root = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.resourceURL : Lexicon.sourceDirectory
        guard let root else { throw Lexicon.ResourceError.missing("Chinese") }
        return root.appendingPathComponent("Chinese")
    }

    private func indexShortForms() {
        var syllables = Set<String>()
        for (py, entries) in dictionary {
            let single = entries.filter { $0.word.count == 1 }
            guard !single.isEmpty else { continue }
            syllables.insert(py)
            for length in 1..<py.count {
                completions[String(py.prefix(length)), default: []] += single.prefix(8)
            }
        }
        // 从词的实际读音分音节，不把所有声母的候选逐一做笛卡尔积。
        for (py, entries) in dictionary where py.count >= 3 {
            guard entries.contains(where: { $0.word.count == 2 }) else { continue }
            for split in 1...min(6, py.count - 1) {
                let a = String(py.prefix(split)), b = String(py.dropFirst(split))
                guard syllables.contains(a), syllables.contains(b),
                      let left = dictionary[a], let right = dictionary[b] else { continue }
                let key = String(a.prefix(1)) + String(b.prefix(1))
                for entry in entries where entry.word.count == 2 {
                    if left.contains(where: { $0.word == entry.word.prefix(1) }) &&
                       right.contains(where: { $0.word == entry.word.suffix(1) }) {
                        completions[key, default: []].append(entry)
                    }
                }
            }
        }
        for key in completions.keys {
            var seen = Set<String>()
            let sorted = completions[key]!.sorted { a, b in
                a.count == b.count ? a.word < b.word : a.count > b.count
            }
            completions[key] = Array(sorted.filter { seen.insert($0.word).inserted }.prefix(24))
        }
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
    private func spelled(_ py: String, afterWord: Bool) -> [Choice] {
        let direct = choices(py)
        if !direct.isEmpty && py != "m" && py != "n" { return direct }
        let letters = Array(py)
        var beams = [[Choice(text: "", tail: "", cost: 0)]]
        for end in 1...letters.count {
            var pool: [Choice] = []
            for start in max(0, end-16)..<end where !beams[start].isEmpty {
                let part = String(letters[start..<end])
                var words = choices(part)
                let short = part == "m" || part == "n"
                if end == letters.count, words.isEmpty || short, let matches = completions[part] {
                    let peak = Double(matches.first?.count ?? 0)
                    let partial = matches.enumerated().map { i, item in
                        let particle = (start > 0 || afterWord) && part.count == 1 &&
                            ["了", "的", "吗", "呢", "吧", "啊"].contains(item.word)
                        let cost = 0.32 * log((peak + 40) / Double(item.count + 40)) + 0.24 * Double(i)
                        return Choice(text: item.word, tail: item.word, cost: cost - (particle ? 0.55 : 0))
                    }
                    words = partial + words.map { Choice(text: $0.text, tail: $0.tail, cost: $0.cost + 2) }
                    pool += join(Array(beams[start].prefix(6)), words, penalty: 4 + 0.18 * Double(part.count))
                } else if !words.isEmpty {
                    // 同样分成两段时，优先保留较长的已拼前缀（完成 + 了）。
                    pool += join(Array(beams[start].prefix(6)), words, penalty: 3 + (start == 0 ? 0 : 0.08 * Double(end-start)))
                }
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
                words = spelled(py, afterWord: i > 0 || !previous.isEmpty)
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
    var consumed = 0
    struct Commit {
        let word: String
        let strokes: [ChineseStroke]
        let page: Int
    }
    var history: [Commit] = []
}
