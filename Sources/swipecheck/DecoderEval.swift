import Foundation
import CoreGraphics
import SwipeCore

/// 一组评测样本：期望的输出文字，以及组成它的单元（合成轨迹按单元依次经过各键）。
struct EvalCase {
    let expected: String
    let units: [String]
    /// 前一个词（上一笔），识别时作为上下文。
    var context: String? = nil
}

/// 生成评测样本：单个词，以及 2 个单元连成的一笔。
func makeEvalSets(entries: [(String, Double)], joiner: String, seed: UInt64, perSet: Int)
    -> [(String, [EvalCase])] {
    var rng = SeededRandom(seed: seed)
    let ranked = entries.map(\.0).filter { SwipeRecognizer.keyPath(for: $0).count >= 2 }
    let short = entries.map(\.0).prefix(300).filter { !$0.isEmpty }
    func single(_ r: Range<Int>) -> [EvalCase] {
        (0..<perSet).map { _ in
            let w = ranked[Int.random(in: r, using: &rng)]
            return EvalCase(expected: w, units: [w])
        }
    }
    let pairs: [EvalCase] = (0..<perSet).map { _ in
        let a = short[Int.random(in: 0..<short.count, using: &rng)]
        let b = short[Int.random(in: 0..<short.count, using: &rng)]
        return EvalCase(expected: a + joiner + b, units: [a, b])
    }
    // 来回折返多的词：理想路线里至少 4 处转角超过 120°（如 shujuji、jiujiu、minimum）。
    func sharpTurns(_ w: String) -> Int {
        let k = SwipeRecognizer.keyPath(for: w)
        guard k.count >= 3 else { return 0 }
        var n = 0
        for i in 1..<(k.count - 1) {
            let a = CGPoint(x: k[i].x - k[i - 1].x, y: k[i].y - k[i - 1].y)
            let b = CGPoint(x: k[i + 1].x - k[i].x, y: k[i + 1].y - k[i].y)
            let cos = (a.x * b.x + a.y * b.y) / max(0.0001, hypot(a.x, a.y) * hypot(b.x, b.y))
            if cos < -0.5 { n += 1 }
        }
        return n
    }
    let zigzag = ranked.prefix(20000).filter { sharpTurns($0) >= 4 }
    var sets: [(String, [EvalCase])] = [
        ("单词 前 1000", single(0..<1000)),
        ("单词 1000–5000", single(1000..<5000)),
        ("两个常用词连滑", pairs),
    ]
    if zigzag.count >= 20 {
        sets.append(("多折返词", (0..<perSet).map { _ in
            let w = zigzag[Int.random(in: 0..<zigzag.count, using: &rng)]
            return EvalCase(expected: w, units: [w])
        }))
    }
    // 英文：真实常见词组（来自二元组表前 3000 个，两个词都在常用词范围内）。
    if joiner == " ", let url = Lexicon.url(named: "bigrams-en"), let bi = try? Lexicon.loadBigrams(from: url) {
        let rank = Dictionary(entries.enumerated().map { ($1.0, $0) }, uniquingKeysWith: { a, _ in a })
        let common = bi.prefix(3000).filter { (rank[$0.0] ?? .max) < 5000 && (rank[$0.1] ?? .max) < 5000
            && SwipeRecognizer.keyPath(for: $0.1).count >= 2 }
        let phrase = (0..<perSet).map { _ -> EvalCase in
            let p = common[Int.random(in: 0..<common.count, using: &rng)]
            return EvalCase(expected: p.0 + " " + p.1, units: [p.0, p.1])
        }
        let follow = (0..<perSet).map { _ -> EvalCase in
            let p = common[Int.random(in: 0..<common.count, using: &rng)]
            return EvalCase(expected: p.1, units: [p.1], context: p.0)
        }
        sets.append(("常见词组连滑", phrase))
        sets.append(("接上一词滑", follow))
    }
    return sets
}

let decoderEvalNoise = [0.15, 0.25, 0.35]

func decoderIdealProbes(pinyin: Bool) -> [String] {
    pinyin ? ["wode", "nide", "women", "xianzai", "dianying", "wodepengyou", "jintian"]
           : ["what is", "hello", "how are you", "thank you", "weather", "the end"]
}

/// `--sloppy`：用带“冲过头、起笔小钩、手抖”的轨迹评测，更接近真人。
let sloppyPaths = CommandLine.arguments.contains("--sloppy")

func synthPath(_ c: EvalCase, noise: Double, rng: inout SeededRandom) -> [CGPoint] {
    SwipeSynth.path(for: c.units.joined(), noise: noise, sloppy: sloppyPaths, rng: &rng)
}

func evaluate(_ rec: StrokeRecognizer, sets: [(String, [EvalCase])], noise: Double, seed: UInt64,
              print show: Bool) -> [(Double, Double)] {
    var rng = SeededRandom(seed: seed)
    var out: [(Double, Double)] = []
    for (name, cases) in sets {
        var top1 = 0, top3 = 0
        var misses: [String] = []
        let start = Date()
        for c in cases {
            let path = synthPath(c, noise: noise, rng: &rng)
            let r = rec.recognize(path, limit: 3, context: c.context).map(\.text)
            if r.first == c.expected { top1 += 1 } else if misses.count < 4 {
                misses.append("\(c.expected)→\(r.first ?? "-")")
            }
            if r.contains(c.expected) { top3 += 1 }
        }
        let n = Double(cases.count)
        out.append((Double(top1) / n, Double(top3) / n))
        if show {
            let ms = Date().timeIntervalSince(start) * 1000 / n
            print(String(format: "  噪声 %.2f  %@  top1 %3.0f%%  top3 %3.0f%%  每次 %.1f ms  例：%@",
                         noise, name.padding(toLength: 12, withPad: " ", startingAt: 0),
                         Double(top1) * 100 / n, Double(top3) * 100 / n, ms, misses.joined(separator: "  ")))
        }
    }
    return out
}

/// `swipecheck --decoder [--lexicon pinyin-zh] [--tune]`
func runDecoderEval(lexiconName: String) throws {
    guard let url = Lexicon.url(named: lexiconName) else { print("找不到词表"); exit(1) }
    let entries = try Lexicon.loadEntries(from: url)
    let pinyin = lexiconName != "words-en"
    let joiner = pinyin ? "" : " "
    let decoder = try PathDecoder.load(lexiconName, withBigrams: !CommandLine.arguments.contains("--no-bigrams"))!
    // 调试：SWIPE_SAMPLES_PER_KEY=0 换回固定 32 个采样点（旧做法）做对比。
    if let v = ProcessInfo.processInfo.environment["SWIPE_SAMPLES_PER_KEY"].flatMap(Double.init) { decoder.params.samplesPerKey = v }
    let old = SwipeRecognizer(lexicon: entries.map { ($0.word, $0.count) })
    print("词表 \(lexiconName)：\(decoder.unitCount) 个单元")

    if CommandLine.arguments.contains("--tune") {
        // 坐标下降：每轮依次试每个参数的几个倍数，保留最好的。调参用种子 7，评测用种子 42。
        let sets = makeEvalSets(entries: entries.map { ($0.word, $0.count) }, joiner: joiner, seed: 7, perSet: 60)
        var p = PathDecoder.Params()
        p.beamWidth = 300
        func score(_ q: PathDecoder.Params) -> (Double, String) {
            decoder.params = q
            let r = evaluate(decoder, sets: sets, noise: 0.25, seed: 11, print: false)
            let s = 0.3 * r[0].0 + 0.2 * r[1].0 + 0.5 * r[2].0
            return (s, String(format: "%.3f [单词 %.2f %.2f 连滑 %.2f]", s, r[0].0, r[1].0, r[2].0))
        }
        let names = ["keyWeight", "lineWeight", "backWeight", "freqWeight", "wordPenalty"]
        func get(_ q: PathDecoder.Params, _ i: Int) -> Double {
            [q.keyWeight, q.lineWeight, q.backWeight, q.freqWeight, q.wordPenalty][i]
        }
        func set(_ q: inout PathDecoder.Params, _ i: Int, _ v: Double) {
            switch i {
            case 0: q.keyWeight = v
            case 1: q.lineWeight = v
            case 2: q.backWeight = v
            case 3: q.freqWeight = v
            default: q.wordPenalty = v
            }
        }
        var best = score(p)
        print("起点 \(best.1)")
        for round in 1...3 {
            for i in 0..<names.count {
                for m in [0.25, 0.5, 2.0, 4.0] {
                    var q = p
                    set(&q, i, get(p, i) * m)
                    let r = score(q)
                    if r.0 > best.0 + 0.001 {
                        p = q; best = r
                        print("第 \(round) 轮 \(names[i]) = \(get(p, i))  \(r.1)")
                    }
                }
            }
        }
        print("结果：" + names.indices.map { "\(names[$0]) \(get(p, $0))" }.joined(separator: ", "))
        return
    }

    let sets = makeEvalSets(entries: entries.map { ($0.word, $0.count) }, joiner: joiner, seed: 42, perSet: 200)
    for noise in decoderEvalNoise {
        print("旧识别器（单词）")
        _ = evaluate(old, sets: Array(sets.prefix(2)), noise: noise, seed: 5, print: true)
        print("新解码器")
        _ = evaluate(decoder, sets: sets, noise: noise, seed: 5, print: true)
    }
    print("\n理想轨迹（正好经过各键心）：")
    for w in decoderIdealProbes(pinyin: pinyin) {
        let path = SwipeRecognizer.keyPath(for: w.replacingOccurrences(of: " ", with: ""))
        let r = decoder.recognize(path, limit: 3).map { c in c.hint.map { "\(c.text)(\($0))" } ?? c.text }
        print("  \(w) → \(r)")
    }
}
