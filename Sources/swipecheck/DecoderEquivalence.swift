import Foundation
import CoreGraphics
import SwipeCore

private struct DecoderPair {
    let current: PathDecoder
    let reference: ReferencePathDecoder
    let entries: [(word: String, count: Double, hint: String?)]

    init(name: String, joiner: String) throws {
        entries = try Lexicon.loadEntries(from: Lexicon.url(named: name)!)
        current = PathDecoder(entries: entries, joiner: joiner)
        // 冻结的参考实现没有相近轨迹的几项（2026-12-13 加的），对比时关掉它们；默认参数的效果由准确率门禁把关。
        current.params = current.params.disambiguationOff()
        reference = ReferencePathDecoder(entries: entries, joiner: joiner)
        if joiner == " " {
            let pairs = try Lexicon.loadBigrams(from: Lexicon.url(named: "bigrams-en")!)
            current.setBigrams(pairs)
            reference.setBigrams(pairs)
        }
    }
}

private func sameCandidates(_ a: [SwipeCandidate], _ b: [ReferenceSwipeCandidate]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy {
        $0.text == $1.text && $0.units == $1.units && $0.hint == $1.hint && $0.score.bitPattern == $1.score.bitPattern
    }
}

/// 先预热两版。同一笔内交替决定哪版先跑，最后取各轮分位数的中位数。
/// 新版和逐笔对比一样关掉了相近轨迹几项，测的不是默认参数的耗时；默认参数看 `--perf`。
func runDecoderTiming() throws -> Bool {
    var matches = true
    print("注意：新版关掉了相近轨迹几项（disambiguationOff），默认参数的耗时看 --perf")
    for (lang, name, joiner) in [("en", "words-en", " "), ("zh", "pinyin-zh", "")] {
        let pair = try DecoderPair(name: name, joiner: joiner)
        let cases = try makePerfStrokes(lang: lang, name: name, joiner: joiner).enumerated().compactMap {
            $0.offset.isMultiple(of: 5) ? $0.element : nil
        }
        var old50: [Double] = [], old95: [Double] = [], new50: [Double] = [], new95: [Double] = []
        for round in 0...5 {
            var oldMS: [Double] = [], newMS: [Double] = []
            for (i, c) in cases.enumerated() {
                let old = { pair.reference.recognize(c.1, limit: 3, times: c.2) }
                let new = { pair.current.recognize(c.1, limit: 3, times: c.2) }
                func timed<T>(_ f: () -> T) -> (T, Double) {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let output = f()
                    return (output, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                }
                let a: ([ReferenceSwipeCandidate], Double), b: ([SwipeCandidate], Double)
                if (i + round).isMultiple(of: 2) {
                    a = timed(old)
                    b = timed(new)
                } else {
                    b = timed(new)
                    a = timed(old)
                }
                if !sameCandidates(b.0, a.0) { matches = false }
                oldMS.append(a.1)
                newMS.append(b.1)
            }
            if round == 0 { continue }
            oldMS.sort()
            newMS.sort()
            let p50 = cases.count / 2, p95 = Int(Double(cases.count) * 0.95)
            old50.append(oldMS[p50])
            old95.append(oldMS[p95])
            new50.append(newMS[p50])
            new95.append(newMS[p95])
        }
        print(String(format: "%@ %d 笔 × 5 轮，p50 / p95 (ms) 旧 %.2f / %.2f，新 %.2f / %.2f", lang, cases.count,
                     old50.sorted()[2], old95.sorted()[2], new50.sorted()[2], new95.sorted()[2]))
    }
    return matches
}

private struct ComparisonStroke {
    let points: [CGPoint]
    let times: [Double]?
    let context: String
    var limit = 3
}

private func compare(_ strokes: [ComparisonStroke], using pair: DecoderPair, learned: UserLexicon) -> Bool {
    guard !strokes.isEmpty else { print("没有轨迹可比"); return false }
    let workers = min(2, strokes.count)  // 2 个就够：4 个时风扇明显（2026-11-29）
    let lock = NSLock()
    var decodes = 0, predictions = 0, differences = 0
    var firstDifference: String?
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
        var d = 0, p = 0, mismatches = 0
        var first: String?
        for i in stride(from: worker, to: strokes.count, by: workers) {
            let stroke = strokes[i]
            for lexicon in [nil, learned] as [UserLexicon?] {
                for context in [nil, stroke.context] as [String?] {
                    let a = pair.reference.recognize(stroke.points, limit: stroke.limit, context: context,
                                                     times: stroke.times, userLexicon: lexicon)
                    let b = pair.current.recognize(stroke.points, limit: stroke.limit, context: context,
                                                   times: stroke.times, userLexicon: lexicon)
                    let matched = sameCandidates(b, a)
                    d += 1
                    if !matched {
                        mismatches += 1
                        if first == nil {
                            first = "第 \(i + 1) 笔的候选不同，词库 \(lexicon != nil)，上下文 \(context != nil)"
                        }
                    }
                    var words = Set((a.compactMap { $0.units.last }) + [stroke.context])
                    if !matched { words.formUnion(b.compactMap { $0.units.last }) }
                    for word in words {
                        p += 1
                        let expected = pair.reference.nextWords(after: word, userLexicon: lexicon)
                        let current = pair.current.nextWords(after: word, userLexicon: lexicon)
                        if expected != current {
                            mismatches += 1
                            if first == nil { first = "第 \(i + 1) 笔的下一词预测不同" }
                        }
                    }
                }
            }
        }
        lock.withLock {
            decodes += d
            predictions += p
            differences += mismatches
            if firstDifference == nil { firstDifference = first }
        }
    }
    print("  \(strokes.count) 笔，\(decodes) 次候选比较，\(predictions) 次下一词比较，\(differences) 处差异")
    if let firstDifference { print("  \(firstDifference)") }
    return differences == 0
}

/// 只用调用方新建的临时词库文件，保存后重新加载以走真实的词库接入路径。
private func comparisonLexicon() throws -> UserLexicon {
    let files = FileManager.default
    let roots = [files.temporaryDirectory, URL(fileURLWithPath: "/tmp")].map {
        $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    }
    guard let path = ProcessInfo.processInfo.environment["SWIPEBOARD_LEXICON"] else {
        throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "请通过 SWIPEBOARD_LEXICON 指定新临时文件"])
    }
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.pathComponents
    guard roots.contains(where: { parent.starts(with: $0) }), !files.fileExists(atPath: path) else {
        throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSLocalizedDescriptionKey: "对比只写不存在的临时文件"])
    }
    let seed = UserLexicon()
    for _ in 0..<4 {
        seed.learn(["world", "swipeboardlexicon"], in: .english, after: "hello")
        seed.learn(["quick", "brown", "fox"], in: .english, after: "the")
        seed.learn(["wo", "de", "ni", "hao", "zongyi"], in: .pinyin)
    }
    try seed.save(to: url)
    let loaded = UserLexicon()
    try loaded.load(from: url)
    guard loaded.learnedCount == seed.learnedCount, loaded.followers(after: "world")["swipeboardlexicon"] == 4 else {
        throw CocoaError(.fileReadCorruptFile)
    }
    return loaded
}

/// 默认检查门禁合成集和传入的真实回放。扩展模式检查 --decoder 的常规和 --sloppy 合成集。
func runDecoderEquivalence(paths: [String], extended: Bool) throws -> Bool {
    let learned = try comparisonLexicon()
    let en = try DecoderPair(name: "words-en", joiner: " ")
    let zh = try DecoderPair(name: "pinyin-zh", joiner: "")
    var matches = true
    for (lang, name, joiner, pair) in [("en", "words-en", " ", en), ("zh", "pinyin-zh", "", zh)] {
        let fallback = lang == "en" ? "the" : "wo"
        if extended {
            let sets = makeEvalSets(entries: pair.entries.map { ($0.word, $0.count) }, joiner: joiner, seed: 42, perSet: 200)
            let probes = decoderIdealProbes(pinyin: lang == "zh")
            let ideal = probes.map {
                ComparisonStroke(points: SwipeRecognizer.keyPath(for: $0.replacingOccurrences(of: " ", with: "")),
                                 times: nil, context: fallback)
            }
            for sloppy in [false, true] {
                var strokes: [ComparisonStroke] = []
                for noise in decoderEvalNoise {
                    var rng = SeededRandom(seed: 5)
                    for (_, cases) in sets {
                        for c in cases {
                            let points = SwipeSynth.path(for: c.units.joined(), noise: noise, sloppy: sloppy, rng: &rng)
                            strokes.append(ComparisonStroke(points: points, times: nil, context: c.context ?? fallback))
                        }
                    }
                }
                if !sloppy { strokes += ideal }
                print("扩展合成 \(lang)，冲过头和手抖 \(sloppy)")
                matches = compare(strokes, using: pair, learned: learned) && matches
            }
        } else {
            let fixed = try makePerfStrokes(lang: lang, name: name, joiner: joiner)
            guard fixed.count == 300 else { return false }
            var strokes = fixed.enumerated().map { i, c in
                let previous = i == 0 ? fallback : fixed[i - 1].0.split(separator: " ").last.map(String.init) ?? fallback
                return ComparisonStroke(points: c.1, times: c.2, context: previous)
            }
            // 模拟大屏模式在手指途中请求首选。另测词库外新词接在已学词对后面。
            strokes += fixed.prefix(20).map { c in
                let count = max(2, c.1.count / 2)
                return ComparisonStroke(points: Array(c.1.prefix(count)), times: Array(c.2.prefix(count)),
                                        context: fallback, limit: 1)
            }
            // 要的候选多到用得上总代价超过截止值的结果时，解码器得放弃跳格子、整笔重算（PathDecoder.decode 的 skipFar）。
            strokes += fixed.prefix(3).map { c in
                ComparisonStroke(points: c.1, times: c.2, context: fallback, limit: 2000)
            }
            let probes = lang == "en" ? ["world", "swipeboardlexicon", "helloworld"] : ["wode", "nihao", "zongyi"]
            strokes += probes.map { ComparisonStroke(points: SwipeRecognizer.keyPath(for: $0), times: nil,
                                                      context: lang == "en" ? "world" : fallback) }
            print("门禁合成 \(lang)")
            matches = compare(strokes, using: pair, learned: learned) && matches
        }
    }
    for path in paths {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let fixed = fixedReplayDatasets.first { $0.name == "futo/\(filename)" }
        let sessions = loadSessions([path], fixedDataset: fixed != nil)
        let recorded = sessions.strokes
        guard !recorded.isEmpty, sessions.skippedLines == 0, sessions.readFailures == 0 else {
            print("没有有效评测数据，或轨迹格式有误：\(path)")
            return false
        }
        if let fixed, !checkReplayCoverage(path, sessions: sessions, english: fixed.english, chinese: fixed.chinese,
                                           stationary: fixed.stationary) {
            return false
        }
        for (language, pair, fallback) in [("EN", en, "the"), ("中", zh, "wo")] {
            let strokes = recorded.filter { $0.language == language }.map {
                ComparisonStroke(points: $0.points, times: $0.times, context: $0.context ?? fallback)
            }
            if strokes.isEmpty { continue }
            print("真实轨迹 \(path) \(language)")
            matches = compare(strokes, using: pair, learned: learned) && matches
        }
    }
    // 预测还要覆盖没有成为笔画结果的语料词和词库新词。
    let words = en.entries.map(\.word) + ["swipeboardlexicon"]
    var predictionDifferences = 0
    for lexicon in [nil, learned] as [UserLexicon?] {
        for word in words where en.current.nextWords(after: word, limit: 8, userLexicon: lexicon)
            != en.reference.nextWords(after: word, limit: 8, userLexicon: lexicon) {
            predictionDifferences += 1
        }
    }
    print("  \(words.count * 2) 次英文词表下一词比较，\(predictionDifferences) 处差异")
    return matches && predictionDifferences == 0
}
