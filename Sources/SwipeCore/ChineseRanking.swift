import Foundation

/// 联想的排序：手编短语和语料搭配按“匹配到多长、有多少条支持”动态加权。
/// 参数在开发集上选定，对比见 docs/experiments.md 的“2026-12-23 中文联想”。
extension ChinesePrediction {
    /// 手编短语按末 1、2、3 个词和整段前文匹配，各自的权重。
    private static let handWeights = [0.15, 0.6, 0.8, 0.4]
    private static let handSmoothing = 2.0
    private static let retrievalWeight = 0.1
    /// 语料里一级前文的可信度：总次数 / (总次数 + 这个数 × 不同后续数)。
    private static let corpusSmoothing = 4.0
    /// 全局最常接的词垫底用的权重。
    private static let globalWeight = 0.05
    /// 前三个照给，第四个起语料占比要够这个数，空出来的位置留给标点。
    private static let minimumShare = 0.02

    /// 搭配表的一行。第一项是 "*" 和总次数（包括没有收进表里的后续），用来估计有多大把握。
    private func contextRow(_ key: String, _ table: ChineseTable) -> (total: Double, entries: ArraySlice<ChineseCount>)? {
        guard let row = table.entries(key), let head = row.first, head.word == "*", head.count > 0 else { return nil }
        return (Double(head.count), row.dropFirst())
    }

    /// 按最少词数切分，末尾 1、2、3 个词各自占几个字。词典里没有的字单独成词。
    private func boundaries(_ text: String, _ lexicon: ChineseTable) -> Set<Int> {
        let chars = Array(text.suffix(16))
        var best: [(cost: Int, from: Int)] = [(0, 0)]
        for end in 1...chars.count {
            var pick = (cost: best[end-1].cost + 3, from: end - 1)
            for start in max(0, end - 6)..<end where end - start > 1 {
                // 同样词数时让靠后的词更长（<=），末词最要紧。
                let cost = best[start].cost + 2
                guard cost <= pick.cost else { continue }
                let word = String(chars[start..<end])
                if phrases.id[word] != nil || lexicon.contains(word) { pick = (cost, start) }
            }
            best.append(pick)
        }
        var out = Set<Int>(), at = chars.count
        for _ in 0..<3 where at > 0 { at = best[at].from; out.insert(chars.count - at) }
        return out
    }

    func blended(_ text: String, context table: ChineseTable, lexicon: ChineseTable) -> [String] {
        struct Item { let word: String; var hand = [0.0, 0.0, 0.0, 0.0], corpus = 0.0, retrieval = 0.0, matched = false }
        var items: [Item] = [], index: [String: Int] = [:]
        func slot(_ word: String) -> Int {
            if let i = index[word] { return i }
            index[word] = items.count
            items.append(Item(word: word))
            return items.count - 1
        }
        let words = segment(text)
        // 同分时手编短语在前，按原来的名次。
        for word in phraseOrder(words, text) { _ = slot(word) }

        // 每一路里各词的占比，乘上这一路的权重。只禁止重复紧挨着的词。
        var routes = (1...min(3, words.count)).map { ($0 - 1, phrases.following(words.suffix($0).joined(), words: $0)) }
        routes.append((3, phrases.following(text, words: nil)))
        var total = [0.0, 0.0, 0.0, 0.0]
        for (k, pool) in routes where !pool.isEmpty {
            total[k] = Double(pool.count)
            for word in pool where !text.hasSuffix(word) {
                let i = slot(word)
                items[i].hand[k] += 1 / total[k]
                items[i].matched = true
            }
        }
        let hits = retrieve(words)
        let sum = hits.reduce(0) { $0 + $1.1 }
        for (word, score) in hits where !text.hasSuffix(word) {
            let i = slot(word)
            items[i].retrieval += score / sum
            items[i].matched = items[i].matched || score > 0
        }

        // 从最短的后缀往长的叠，越长、次数越多的那级占得越多。单字只在它自己成词时才查：“哈利波特”不拿“特”去查。
        var mix: [Int: Double] = [:]
        if let row = contextRow("", table) {
            for entry in row.entries where !text.hasSuffix(entry.word) { mix[slot(entry.word)] = Self.globalWeight * Double(entry.count) / row.total }
        }
        let single = boundaries(text, lexicon).contains(1)
        let levels = stride(from: min(text.count, 7), through: 1, by: -1).filter { $0 > 1 || single }.compactMap { contextRow(String(text.suffix($0)), table) }
        for row in levels.reversed() {
            let trust = row.total / (row.total + Self.corpusSmoothing * Double(row.entries.count + 1))
            for key in mix.keys { mix[key]! *= 1 - trust }
            for entry in row.entries where !text.hasSuffix(entry.word) {
                mix[slot(entry.word), default: 0] += trust * (Double(entry.count) / row.total)
            }
        }
        for (i, p) in mix { items[i].corpus = p }

        func score(_ item: Item) -> Double {
            var sum = item.corpus + Self.retrievalWeight * item.retrieval
            for k in 0..<4 { sum += total[k] / (total[k] + Self.handSmoothing) * Self.handWeights[k] * item.hand[k] }
            return sum
        }
        let scores = items.map(score)
        let order = items.indices.sorted { scores[$0] == scores[$1] ? $0 < $1 : scores[$0] > scores[$1] }.prefix(24)
        return order.enumerated().compactMap { place, i in
            place < 3 || items[i].matched || items[i].corpus >= Self.minimumShare ? items[i].word : nil
        }
    }
}
