import Foundation
import CoreGraphics
import CryptoKit
import SwipeCore

/// 测试平台记录下来的一笔。
struct RecordedStroke {
    let file: String
    let language: String
    let points: [CGPoint]
    let times: [Double]
    /// 采样模式下的正确答案；打字测试里为空。
    let label: String?
    /// 记录时识别出的候选（当时的算法）。
    let recorded: [String]
    /// 前一个词（FUTO 数据集里同一句话的上一个词）。
    var context: String? = nil
    var labelUnits: [String]? = nil
    var session: Int = 0
}

struct RecordedSubmit {
    let language: String
    let target: String
    let typed: String
    let seconds: Double
    let editDistance: Int
}

struct ReplaySessions {
    var strokes: [RecordedStroke] = []
    var submits: [RecordedSubmit] = []
    var files: [String] = []
    var skippedLines = 0
    var readFailures = 0
    var stationaryStrokes = 0
    var digest: String?
}

/// 读一个或多个 .jsonl 文件（或目录下的全部 .jsonl）。
func loadSessions(_ paths: [String], fixedDataset: Bool = false) -> ReplaySessions {
    var result = ReplaySessions()
    var digest = fixedDataset ? SHA256() : nil
    func unreadable(_ path: String, _ reason: String) {
        result.readFailures += 1
        print("\(path)：\(reason)")
    }
    for p in paths {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &isDirectory) else {
            unreadable(p, "找不到评测数据")
            continue
        }
        guard isDirectory.boolValue else { result.files.append(p); continue }
        do {
            let items = try FileManager.default.contentsOfDirectory(atPath: p).filter { $0.hasSuffix(".jsonl") }.sorted()
            result.files += items.map { (p as NSString).appendingPathComponent($0) }
        } catch {
            unreadable(p, "无法列出评测文件：\(error.localizedDescription)")
        }
    }
    var session = 0
    for f in result.files {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: f))
        } catch {
            unreadable(f, "无法读取评测文件：\(error.localizedDescription)")
            continue
        }
        if digest != nil {
            if paths == [f] {
                digest?.update(data: data)
            } else {
                // 目录按文件名排序，每个文件计入「文件名 + NUL + 32 字节内容摘要」。
                digest?.update(data: Data((f as NSString).lastPathComponent.utf8))
                digest?.update(data: Data([0]))
                digest?.update(data: Data(SHA256.hash(data: data)))
            }
        }
        guard !data.isEmpty else { continue }
        session += 1
        var sessionLang = "EN"
        // 按 LF 分行，保留行号。最后一个 LF 是行结束符，不另算一条空行。
        let body = data.last == 0x0a ? data.dropLast() : data[...]
        for (index, line) in body.split(separator: 0x0a, omittingEmptySubsequences: false).enumerated() {
            func skip(_ reason: String) {
                result.skippedLines += 1
                print("\(f):\(index + 1)：跳过，\(reason)")
            }
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else {
                skip("JSON 或记录类型无效")
                continue
            }
            switch type {
            case "session":
                session += 1
                sessionLang = obj["language"] as? String ?? sessionLang
            case "stroke":
                guard let raw = obj["points"] as? [[Double]], raw.count >= 2,
                      raw.allSatisfy({ $0.count >= 2 && $0.allSatisfy(\.isFinite) }) else {
                    skip("轨迹点无效")
                    continue
                }
                let language = obj["language"] as? String ?? sessionLang
                guard language == "EN" || language == "中" else {
                    skip("滑动语言无效")
                    continue
                }
                let label = obj["label"] as? String
                if fixedDataset, label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    skip("缺少有效答案")
                    continue
                }
                let points = raw.map { CGPoint(x: $0[0], y: $0[1]) }
                if fixedDataset {
                    let length = Geometry.pathLength(points)
                    if length == 0 {
                        // FUTO 固定集含已知零位移记录，保留评分的原始分母。
                        result.stationaryStrokes += 1
                        print("\(f):\(index + 1)：零位移轨迹")
                    } else if !length.isFinite {
                        skip("轨迹长度无效")
                        continue
                    }
                }
                let cands = (obj["candidates"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                result.strokes.append(RecordedStroke(
                    file: (f as NSString).lastPathComponent,
                    language: language,
                    points: points,
                    times: raw.map { $0.count > 2 ? $0[2] : 0 },
                    label: label,
                    recorded: cands,
                    context: obj["context"] as? String,
                    labelUnits: obj["units"] as? [String],
                    session: session))
            case "submit":
                result.submits.append(RecordedSubmit(
                    language: sessionLang,
                    target: obj["target"] as? String ?? "",
                    typed: obj["typed"] as? String ?? "",
                    seconds: obj["seconds"] as? Double ?? 0,
                    editDistance: obj["editDistance"] as? Int ?? 0))
            case "tap", "pick", "language", "cursor", "deleteWords", "undo", "redo",
                 "predict", "contextBreak", "skip", "prompt", "end", "text":
                break   // 有效的记录，但不参与轨迹或打字测试回放。
            default:
                skip("未知记录类型")
            }
        }
    }
    if result.skippedLines > 0 || result.readFailures > 0 {
        print("跳过 \(result.skippedLines) 行，\(result.readFailures) 处无法读取")
    }
    result.digest = digest.map { $0.finalize().map { String(format: "%02x", $0) }.joined() }
    return result
}

func checkReplayCoverage(_ path: String, sessions: ReplaySessions, english: Int, chinese: Int, stationary: Int) -> Bool {
    let en = sessions.strokes.filter { $0.language == "EN" }.count
    let zh = sessions.strokes.count - en
    let zero = sessions.stationaryStrokes
    let ok = en == english && zh == chinese && zero == stationary && sessions.skippedLines == 0 && sessions.readFailures == 0
    print("\(path)：英文 \(en)/\(english) 笔，中文 \(zh)/\(chinese) 笔，零位移 \(zero)/\(stationary) 笔\(ok ? "" : "，评测数据校验失败")")
    return ok
}

let fixedReplayDatasets: [(name: String, english: Int, chinese: Int, stationary: Int)] = [
    ("user/train", 28, 20, 0), ("user/test", 37, 20, 0),
    ("futo/futo-dev-1000.jsonl", 1000, 0, 7), ("futo/futo-test-3000.jsonl", 3000, 0, 22),
]

/// 准确率和解码对比共用的固定评测集。换数据时同时检查笔数和门禁的准确率基线。
func checkFixedReplayData(root: String, updateDigests: Bool) throws -> Bool {
    let manifest = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../perf/replay-digests.json").standardizedFileURL
    let expected = updateDigests ? [:] : try JSONDecoder().decode([String: String].self, from: Data(contentsOf: manifest))
    var actual: [String: String] = [:]
    var valid = true
    var changed = false
    for (name, en, zh, stationary) in fixedReplayDatasets {
        let path = (root as NSString).appendingPathComponent(name)
        let sessions = loadSessions([path], fixedDataset: true)
        valid = checkReplayCoverage(path, sessions: sessions, english: en, chinese: zh, stationary: stationary) && valid
        actual[name] = sessions.digest
        if !updateDigests, actual[name] != expected[name] {
            print("\(name)：评测数据变了（SHA-256 摘要不一致）")
            changed = true
        }
    }
    if changed {
        print("确认后用 `nice -n 10 .build/release/swipecheck --update-replay-digests \"评测数据目录\"` 更新摘要。")
        return false
    }
    if valid, updateDigests {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(actual)
        data.append(0x0a)
        try data.write(to: manifest, options: .atomic)
        print("已更新 perf/replay-digests.json")
    }
    return valid
}

/// 识别器：每种语言新旧各一个。
struct Recognizers {
    let decoder: [String: PathDecoder]
    let old: [String: SwipeRecognizer]
    var vocab: [String: Set<String>] = [:]

    static func load(includeOld: Bool = true) throws -> Recognizers {
        var d: [String: PathDecoder] = [:], o: [String: SwipeRecognizer] = [:], v: [String: Set<String>] = [:]
        for (lang, name) in [("EN", "words-en"), ("中", "pinyin-zh")] {
            guard let url = Lexicon.url(named: name) else { continue }
            d[lang] = try PathDecoder.load(name, withBigrams: !CommandLine.arguments.contains("--no-bigrams"))
            // 调试：SWIPE_PAUSE_WEIGHT=0 关掉停顿判断，或试别的权重。
            if let w = ProcessInfo.processInfo.environment["SWIPE_PAUSE_WEIGHT"].flatMap(Double.init) { d[lang]?.params.pauseWeight = w }
            if let v = ProcessInfo.processInfo.environment["SWIPE_SAMPLES_PER_KEY"].flatMap(Double.init) { d[lang]?.params.samplesPerKey = v }
            if let v = ProcessInfo.processInfo.environment["SWIPE_BACK_WEIGHT"].flatMap(Double.init) { d[lang]?.params.backWeight = v }
            if includeOld {
                let e = try Lexicon.loadEntries(from: url)
                o[lang] = SwipeRecognizer(lexicon: e.map { ($0.word, $0.count) })
                v[lang] = Set(e.map(\.word))
            }
        }
        return Recognizers(decoder: d, old: o, vocab: v)
    }
}

/// `swipecheck --replay --tune`：用真实采样 + 带大幅冲过头的合成轨迹调解码器参数（坐标下降）。
/// 真实数据少（几十笔），只用它容易过拟合：分数 = 真实 50% + 冲过头合成 25% + 规整合成 25%。
/// 同时给了 FUTO 数据（文件名带 futo）时：用户 35% + FUTO 35% + 两种合成各 15%。调参请用 FUTO 的 dev 集，评测用 test 集。
func tuneOnReal(strokes: [RecordedStroke]) throws {
    let labeled = strokes.filter { $0.label != nil }
    var decoders: [String: PathDecoder] = [:]
    var synth: [String: [(String, [CGPoint])]] = [:]
    var cleanSynth: [String: [(String, [CGPoint])]] = [:]
    var rng = SeededRandom(seed: 21)
    for (lang, name) in [("EN", "words-en"), ("中", "pinyin-zh")] {
        guard let url = Lexicon.url(named: name) else { continue }
        let e = try Lexicon.loadEntries(from: url)
        let joiner = name == "words-en" ? " " : ""
        decoders[lang] = try PathDecoder.load(name, withBigrams: !CommandLine.arguments.contains("--no-bigrams"))
        let words = e.prefix(2000).map(\.word).filter { SwipeRecognizer.keyPath(for: $0).count >= 2 }
        var cases: [(String, [CGPoint])] = []
        for _ in 0..<60 {
            let w = words[Int.random(in: 0..<words.count, using: &rng)]
            cases.append((w, SwipeSynth.path(for: w, noise: 0.2, sloppy: true, rng: &rng)))
        }
        for _ in 0..<30 {
            let a = words[Int.random(in: 0..<300, using: &rng)], b = words[Int.random(in: 0..<300, using: &rng)]
            cases.append((a + joiner + b, SwipeSynth.path(for: a + b, noise: 0.2, sloppy: true, rng: &rng)))
        }
        synth[lang] = cases
        // 规整的合成轨迹：防止只顾冲过头的情况、把干净轨迹调坏。
        var clean: [(String, [CGPoint])] = []
        for _ in 0..<50 {
            let w = words[Int.random(in: 0..<words.count, using: &rng)]
            clean.append((w, SwipeSynth.path(for: w, noise: 0.25, rng: &rng)))
        }
        for _ in 0..<50 {
            let a = words[Int.random(in: 0..<300, using: &rng)], b = words[Int.random(in: 0..<300, using: &rng)]
            clean.append((a + joiner + b, SwipeSynth.path(for: a + b, noise: 0.25, rng: &rng)))
        }
        cleanSynth[lang] = clean
    }
    func score(_ p: PathDecoder.Params) -> (Double, String) {
        for d in decoders.values { d.params = p }
        // 真人记录分两组：文件名带 futo 的是 FUTO 数据集（手机手指），其余是用户在触控板上录的。
        var real = 0, realN = 0, fu = 0, fuN = 0, syn = 0, synN = 0
        for s in labeled {
            guard let d = decoders[s.language] else { continue }
            let ok = d.recognize(s.points, limit: 1, context: s.context, times: s.times).first?.text == s.label
            if s.file.contains("futo") {
                fuN += 1; if ok { fu += 1 }
            } else {
                realN += 1; if ok { real += 1 }
            }
        }
        for (lang, cases) in synth {
            for (want, pts) in cases {
                synN += 1
                if decoders[lang]?.recognize(pts, limit: 1).first?.text == want { syn += 1 }
            }
        }
        var cl = 0, clN = 0
        for (lang, cases) in cleanSynth {
            for (want, pts) in cases {
                clN += 1
                if decoders[lang]?.recognize(pts, limit: 1).first?.text == want { cl += 1 }
            }
        }
        let r = Double(real) / Double(max(realN, 1)), sy = Double(syn) / Double(max(synN, 1))
        let c = Double(cl) / Double(max(clN, 1)), f = Double(fu) / Double(max(fuN, 1))
        // 有 FUTO 数据时：用户 35% + FUTO 35% + 两种合成各 15%；没有时：用户 50% + 两种合成各 25%。
        let total = fuN > 0 ? 0.35 * r + 0.35 * f + 0.15 * sy + 0.15 * c : 0.5 * r + 0.25 * sy + 0.25 * c
        return (total, String(format: "%.3f（用户 %d/%d，FUTO %d/%d，冲过头合成 %d/%d，规整合成 %d/%d）",
                              total, real, realN, fu, fuN, syn, synN, cl, clN))
    }
    var p = PathDecoder.Params()
    p.beamWidth = 300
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
        var improved = false
        for i in 0..<names.count {
            for m in [0.25, 0.5, 2.0, 4.0] {
                var q = p
                set(&q, i, get(p, i) * m)
                let r = score(q)
                if r.0 > best.0 + 0.001 {
                    p = q; best = r; improved = true
                    print("第 \(round) 轮 \(names[i]) = \(get(p, i))  \(r.1)")
                }
            }
        }
        if !improved { break }
    }
    print("结果：" + names.indices.map { "\(names[$0]) \(get(p, $0))" }.joined(separator: ", "))
}

/// `swipecheck --replay <文件或目录>...`：用真实轨迹对比新旧算法。
/// `swipecheck --report out.html <文件或目录>...`：另外生成一页 HTML 报告。
func runReplay(paths: [String], reportPath: String?, jsonPath: String? = nil) throws {
    let sessions = loadSessions(paths)
    let (strokes, submits, files) = (sessions.strokes, sessions.submits, sessions.files)
    print("读取 \(files.count) 个记录文件：\(strokes.count) 笔滑动，其中有正确答案的 \(strokes.filter { $0.label != nil }.count) 笔；\(submits.count) 条打字测试")
    guard !files.isEmpty else { return }
    if CommandLine.arguments.contains("--tune") { try tuneOnReal(strokes: strokes); return }
    let recs = try Recognizers.load()

    var rows: [(stroke: RecordedStroke, new: [String], old: [String])] = []
    var decodeMs: [String: [Double]] = [:]
    for s in strokes {
        // --context：把记录里的上一个词作为上下文（FUTO 数据有，测试平台的采样没有）。
        let ctx = CommandLine.arguments.contains("--context") ? s.context : nil
        let t0 = Date()
        let new = recs.decoder[s.language]?.recognize(s.points, limit: 3, context: ctx, times: s.times).map(\.text) ?? []
        decodeMs[s.language, default: []].append(Date().timeIntervalSince(t0) * 1000)
        let oldR: [String] = jsonPath != nil ? [] : recs.old[s.language].map { r in
            let c: [SwipeCandidate] = r.recognize(s.points, limit: 3)
            return c.map(\.text)
        } ?? []
        rows.append((s, new, oldR))
    }

    for (lang, ms) in decodeMs.sorted(by: { $0.key < $1.key }) where !ms.isEmpty {
        let s = ms.sorted()
        func q(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count) * p))] }
        print(String(format: "[%@] 新解码器每笔耗时：中位数 %.0f ms，90%% %.0f ms，99%% %.0f ms，最长 %.0f ms（%d 笔）",
                     lang, q(0.5), q(0.9), q(0.99), s.last!, s.count))
    }
    var metrics: [String: Double] = [:]
    for lang in ["EN", "中"] {
        let labeled = rows.filter { $0.stroke.language == lang && $0.stroke.label != nil }
        guard !labeled.isEmpty else { continue }
        let n1 = labeled.filter { $0.new.first == $0.stroke.label }.count
        let n3 = labeled.filter { $0.new.contains($0.stroke.label!) }.count
        let key = lang == "EN" ? "en" : "zh"
        metrics["\(key)_top1_pct"] = Double(n1) * 100 / Double(labeled.count)
        metrics["\(key)_top3_pct"] = Double(n3) * 100 / Double(labeled.count)
        metrics["\(key)_strokes"] = Double(labeled.count)
        let o1 = labeled.filter { $0.old.first == $0.stroke.label }.count
        let o3 = labeled.filter { $0.old.contains($0.stroke.label!) }.count
        print("\n[\(lang)] 共 \(labeled.count) 笔有答案")
        print("  新解码器：首选 \(n1)，前 3 \(n3)")
        if jsonPath == nil { print("  旧识别器：首选 \(o1)，前 3 \(o3)（旧识别器不能一笔多词）") }
        // 答案里有词表外的词时，另算“词表内”的准确率（词表外的词不可能认对）。
        if let vocab = recs.vocab[lang] {
            // 英文答案按空格分词；拼音答案是连写的（womende），能切成词表里的单元就算词表内。
            let inv = labeled.filter { r in
                lang == "中" ? segmentable(r.stroke.label!, vocab)
                    : r.stroke.label!.split(separator: " ").allSatisfy { vocab.contains(String($0)) }
            }
            if inv.count < labeled.count {
                let i1 = inv.filter { $0.new.first == $0.stroke.label }.count
                let i3 = inv.filter { $0.new.contains($0.stroke.label!) }.count
                let q1 = inv.filter { $0.old.first == $0.stroke.label }.count
                func pc(_ a: Int, _ b: Int) -> String { String(format: "%.1f%%", Double(a) * 100 / Double(max(b, 1))) }
                print("  其中词表内 \(inv.count) 笔（词表外 \(labeled.count - inv.count) 笔）：新解码器首选 \(pc(i1, inv.count))、前 3 \(pc(i3, inv.count))；旧识别器首选 \(pc(q1, inv.count))")
            }
        }
        // 先筛出认错的，再取前 200 条。
        for r in labeled.filter({ $0.new.first != $0.stroke.label }).prefix(CommandLine.arguments.contains("--all-misses") ? .max : 200) {
            print("  ✗ \(r.stroke.label!) → 新 \(r.new)  旧 \(r.old)")
        }
    }

    if let jsonPath {
        let data = try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: URL(fileURLWithPath: jsonPath))
    }

    if !submits.isEmpty {
        print("\n[打字测试]")
        for lang in ["EN", "中"] {
            let s = submits.filter { $0.language == lang }
            guard !s.isEmpty else { continue }
            let chars = s.reduce(0) { $0 + $1.target.count }
            let secs = s.reduce(0) { $0 + $1.seconds }
            let errs = s.reduce(0) { $0 + $1.editDistance }
            let perMin = Double(chars) / max(secs, 0.1) * 60
            let speed = lang == "EN" ? String(format: "%.1f 词/分钟", perMin / 5) : String(format: "%.1f 字/分钟", perMin)
            print("  \(lang)：\(s.count) 条，\(speed)，准确率 \(String(format: "%.0f%%", max(0, 1 - Double(errs) / Double(max(chars, 1))) * 100))")
        }
    }

    if let out = reportPath {
        try writeReport(rows: rows, submits: submits, files: files, to: out)
        print("\n报告：\(out)")
    }
}

// MARK: - HTML 报告

private func esc(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

/// 一笔的 SVG：键盘、用户轨迹（蓝）、正确答案的理想路线（橙虚线）。
private func strokeSVG(_ s: RecordedStroke) -> String {
    let u = 26.0
    let w = KeyboardLayout.width * u, h = KeyboardLayout.rows * u
    var svg = "<svg viewBox=\"-6 -6 \(w + 12) \(h + 12)\" width=\"\(Int(w + 12))\" height=\"\(Int(h + 12))\">"
    for k in KeyboardLayout.keys(for: .letters) {
        let r = k.frame
        svg += "<rect x=\"\(r.minX * u + 1)\" y=\"\(r.minY * u + 1)\" width=\"\(r.width * u - 2)\" height=\"\(r.height * u - 2)\" rx=\"3\" class=\"key\"/>"
        if k.isLetter {
            svg += "<text x=\"\(r.midX * u)\" y=\"\(r.midY * u + 4)\" class=\"kl\">\(esc(k.label))</text>"
        }
    }
    if let label = s.label {
        let ideal = SwipeRecognizer.keyPath(for: label.replacingOccurrences(of: " ", with: ""))
        if ideal.count > 1 {
            svg += "<polyline class=\"ideal\" points=\"" + ideal.map { "\($0.x * u),\($0.y * u)" }.joined(separator: " ") + "\"/>"
        }
    }
    if s.points.count > 1 {
        svg += "<polyline class=\"path\" points=\"" + s.points.map { "\($0.x * u),\($0.y * u)" }.joined(separator: " ") + "\"/>"
        let p0 = s.points[0]
        svg += "<circle cx=\"\(p0.x * u)\" cy=\"\(p0.y * u)\" r=\"4\" class=\"start\"/>"
    }
    return svg + "</svg>"
}

private func writeReport(rows: [(stroke: RecordedStroke, new: [String], old: [String])],
                         submits: [RecordedSubmit], files: [String], to out: String) throws {
    var html = """
    <!doctype html><html lang="zh"><meta charset="utf-8"><title>SwipeBoard 测试报告</title>
    <style>
    body{font:15px -apple-system,"PingFang SC",sans-serif;margin:24px;background:#fafafa;color:#222}
    h1{font-size:22px} h2{font-size:18px;margin-top:28px}
    .grid{display:flex;flex-wrap:wrap;gap:14px}
    .card{background:#fff;border:1px solid #ddd;border-radius:8px;padding:10px;width:290px}
    .card.bad{border-color:#d33}
    .key{fill:#eee;stroke:#ccc}.kl{font-size:11px;fill:#888;text-anchor:middle}
    .path{fill:none;stroke:#1a73e8;stroke-width:2.5;stroke-linecap:round;stroke-linejoin:round}
    .ideal{fill:none;stroke:#f29900;stroke-width:1.5;stroke-dasharray:4 3}
    .start{fill:#1a73e8}
    .ok{color:#188038}.no{color:#d33}.dim{color:#777;font-size:13px}
    table{border-collapse:collapse}td,th{border:1px solid #ddd;padding:4px 8px;text-align:left}
    </style>
    <h1>SwipeBoard 测试报告</h1>
    <p class="dim">来源：\(files.map { esc(($0 as NSString).lastPathComponent) }.joined(separator: "，"))<br>
    蓝线：你的轨迹（圆点是起点）；橙色虚线：正确答案经过各键心的理想路线。“新”“旧”是用现在的算法重新识别的结果，“当时”是记录时显示的候选。</p>
    """
    if !submits.isEmpty {
        html += "<h2>打字测试</h2><table><tr><th>题目</th><th>打出</th><th>用时</th><th>错</th></tr>"
        for s in submits {
            html += "<tr><td>\(esc(s.target))</td><td>\(esc(s.typed))</td><td>\(s.seconds) 秒</td><td>\(s.editDistance)</td></tr>"
        }
        html += "</table>"
    }
    for lang in ["EN", "中"] {
        let rs = rows.filter { $0.stroke.language == lang }
        guard !rs.isEmpty else { continue }
        html += "<h2>\(lang == "EN" ? "英文" : "中文")滑动（\(rs.count) 笔）</h2><div class=\"grid\">"
        for r in rs {
            let ok = r.stroke.label.map { r.new.first == $0 }
            let dur = r.stroke.times.last.map { String(format: "%.0f ms", $0) } ?? ""
            html += "<div class=\"card\(ok == false ? " bad" : "")\">"
            if let l = r.stroke.label {
                html += "<div><b>\(esc(l))</b> <span class=\"\(ok == true ? "ok" : "no")\">\(ok == true ? "✓" : "✗")</span> <span class=\"dim\">\(dur)</span></div>"
            } else {
                html += "<div class=\"dim\">打字测试中的一笔 · \(dur)</div>"
            }
            html += strokeSVG(r.stroke)
            html += "<div>新：\(esc(r.new.joined(separator: " / ")))</div>"
            html += "<div class=\"dim\">旧：\(esc(r.old.joined(separator: " / ")))</div>"
            html += "<div class=\"dim\">当时：\(esc(r.stroke.recorded.joined(separator: " / ")))</div></div>"
        }
        html += "</div>"
    }
    try html.write(toFile: out, atomically: true, encoding: .utf8)
}

/// s 能不能整个切成 vocab 里的词（连写的拼音用）。
func segmentable(_ s: String, _ vocab: Set<String>) -> Bool {
    let c = Array(s)
    guard !c.isEmpty else { return false }
    var ok = [Bool](repeating: false, count: c.count + 1)
    ok[0] = true
    for i in 0..<c.count where ok[i] {
        for j in (i + 1)...c.count where !ok[j] && vocab.contains(String(c[i..<j])) { ok[j] = true }
    }
    return ok[c.count]
}
