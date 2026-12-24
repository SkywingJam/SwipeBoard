import Foundation
import CoreGraphics
import CryptoKit
import SwipeCore

/// `swipecheck --decoder-check [评测数据目录] [--json 文件] [--update]`：识别结果和存档逐笔比，同一趟算出真实轨迹的准确率。
///
/// 每笔识别 4 次（有无个人词库 × 有无上文），全部候选（约 30 个）的文字、拆分、提示和分数（按位）合成一个摘要，
/// 和 `perf/decoder-golden.json` 比。识别没打算变时必须一笔不差。有意改了识别，看过准确率再用 `--update` 重写存档。
/// 存档按位比分数，换编译器或 macOS 后数学函数的末位可能变：先在没改过的代码上跑一遍，那里也不同就重写存档。
func runDecoderCheck(root: String?, jsonPath: String?, update: Bool) throws -> Bool {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../perf/decoder-golden.json").standardizedFileURL
    let golden = update ? [:] : try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: file))
    guard let en = try PathDecoder.load("words-en"), let zh = try PathDecoder.load("pinyin-zh") else { print("找不到词表"); return false }
    let learned = try sampleLexicon()
    var actual: [String: [String]] = [:], metrics: [String: Double] = [:]
    var valid = true

    var sets: [(name: String, strokes: [CheckStroke])] = [("synthetic/en", try syntheticStrokes("en")), ("synthetic/zh", try syntheticStrokes("zh"))]
    if let root {
        guard let data = try loadFixedReplayData(root: root) else { return false }
        sets += data.map { name, strokes in
            (name, strokes.map { s in
                CheckStroke(chinese: s.language == "中", points: s.points, times: s.times,
                            context: s.context ?? (s.language == "中" ? "wo" : "the"), label: s.label,
                            scoredWithContext: s.context != nil && name.hasPrefix("futo/"))
            })
        }
    }
    for (name, strokes) in sets {
        var digests = [String](repeating: "", count: strokes.count), tops = [String?](repeating: nil, count: strokes.count), shortened = 0
        let lock = NSLock(), workers = 2   // 再多风扇就明显了
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for i in stride(from: worker, to: strokes.count, by: workers) {
                let s = strokes[i], decoder = s.chinese ? zh : en
                var hash = SHA256(), top: String?
                for lexicon in [nil, learned] as [UserLexicon?] {
                    for context in [nil, s.context] as [String?] {
                        let found = decoder.recognize(s.points, limit: 100, context: context, times: s.times, userLexicon: lexicon)
                        if lexicon == nil, (context != nil) == s.scoredWithContext { top = found.first?.text }
                        // App 平时只要前 3 个，要和全部候选的开头一样。合成轨迹上查就够。
                        if name.hasPrefix("synthetic/"), lexicon != nil, context != nil,
                           decoder.recognize(s.points, limit: 3, context: context, times: s.times, userLexicon: lexicon) != Array(found.prefix(3)) {
                            lock.withLock { shortened += 1 }
                        }
                        for c in found {
                            hash.update(data: Data("\(c.text)|\(c.units)|\(c.hint ?? "-")|\(c.score.bitPattern)\n".utf8))
                        }
                        hash.update(data: Data([0]))
                    }
                }
                let digest = hash.short
                lock.withLock { digests[i] = digest; tops[i] = top }
            }
        }
        actual[name] = digests
        if shortened > 0 { print("\(name)：\(shortened) 笔只要前 3 个时和全部候选的开头不同"); valid = false }
        // 准确率：FUTO 用记录里的上一词，用户采样没有上一词。
        if name.hasPrefix("user/test") || name.hasPrefix("futo/") {
            for (key, chinese) in [("en", false), ("zh", true)] {
                let scored = strokes.indices.filter { strokes[$0].chinese == chinese }
                guard !scored.isEmpty else { continue }
                let hit = scored.filter { tops[$0] == strokes[$0].label }.count
                let metric = name == "user/test" ? "real_\(key)_top1_pct" : name.contains("dev") ? "futo_dev_top1_pct" : "futo_top1_pct"
                metrics[metric] = Double(hit) * 100 / Double(scored.count)
                print("\(name)：首选 \(hit)/\(scored.count)")
            }
        }
    }
    // 英文下一词推荐：词表里的每个词，每千个合成一个摘要。
    let words = (0..<en.unitCount).map { en.unit(at: $0).text } + ["swipeboardlexicon"]
    actual["next-words"] = stride(from: 0, to: words.count, by: 1000).map { from in
        var hash = SHA256()
        for word in words[from..<min(from + 1000, words.count)] {
            for lexicon in [nil, learned] as [UserLexicon?] {
                hash.update(data: Data("\(word)|\(en.nextWords(after: word, limit: 8, userLexicon: lexicon))\n".utf8))
            }
        }
        return hash.short
    }

    if update {
        guard root != nil else { print("重写存档要给评测数据目录"); return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try (encoder.encode(actual) + [0x0a]).write(to: file, options: .atomic)
        print("已重写 perf/decoder-golden.json")
    } else {
        for (name, now) in actual.sorted(by: { $0.key < $1.key }) {
            let old = golden[name] ?? []
            let different = now.indices.filter { !old.indices.contains($0) || old[$0] != now[$0] }
            valid = valid && different.isEmpty && old.count == now.count
            print("\(name)：\(now.count) 项，\(different.count) 处和存档不同\(old.count == now.count ? "" : "，存档有 \(old.count) 项")")
            if !different.isEmpty { print("  第 \(different.prefix(10).map { String($0 + 1) }.joined(separator: "、")) 项") }
        }
    }
    if let jsonPath {
        try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: jsonPath))
    }
    return valid
}

private struct CheckStroke {
    var chinese = false
    let points: [CGPoint]
    let times: [Double]?
    let context: String
    var label: String?
    var scoredWithContext = false
}

private extension SHA256 {
    /// 前 4 字节，够区分一笔变没变。
    var short: String { finalize().prefix(4).map { String(format: "%02x", $0) }.joined() }
}

/// 门禁的固定合成轨迹，加上几种特别的要法。
private func syntheticStrokes(_ lang: String) throws -> [CheckStroke] {
    let chinese = lang == "zh", fallback = chinese ? "wo" : "the"
    let fixed = try makePerfStrokes(lang: lang, name: chinese ? "pinyin-zh" : "words-en", joiner: chinese ? "" : " ")
    var strokes = fixed.enumerated().map { i, c in
        CheckStroke(chinese: chinese, points: c.1, times: c.2,
                    context: i == 0 ? fallback : fixed[i - 1].0.split(separator: " ").last.map(String.init) ?? fallback)
    }
    // 大屏模式在手指途中请求首选。
    strokes += fixed.prefix(20).map { c in
        let count = max(2, c.1.count / 2)
        return CheckStroke(chinese: chinese, points: Array(c.1.prefix(count)), times: Array(c.2.prefix(count)), context: fallback)
    }
    // 词库里的新词接在已学词对后面。
    strokes += (chinese ? ["wode", "nihao", "zongyi"] : ["world", "swipeboardlexicon", "helloworld"]).map {
        CheckStroke(chinese: chinese, points: KeyboardLayout.keyPath(for: $0), times: nil, context: chinese ? fallback : "world")
    }
    return strokes
}

/// 含基础词、词表外的英文词、拼音和英文词对。存盘再读回来，走真实的词库接入路径。
private func sampleLexicon() throws -> UserLexicon {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("decoder-check-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let seed = UserLexicon(), loaded = UserLexicon()
    for _ in 0..<4 {
        seed.learn(["world", "swipeboardlexicon"], in: .english, after: "hello")
        seed.learn(["quick", "brown", "fox"], in: .english, after: "the")
        seed.learn(["wo", "de", "ni", "hao", "zongyi"], in: .pinyin)
    }
    try seed.save(to: url)
    try loaded.load(from: url)
    guard loaded.learnedCount == seed.learnedCount, loaded.followers(after: "world")["swipeboardlexicon"] == 4 else { throw CocoaError(.fileReadCorruptFile) }
    return loaded
}
