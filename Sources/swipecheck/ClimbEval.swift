import Foundation
import CoreGraphics
import SwipeCore

/// `swipecheck --climb [--context] [--workers N] [--set 名=值]... [--dump 输出.jsonl] <文件或目录>...`
/// 爬坡实验用：并行回放真实轨迹，按语言报告首选、前 3 命中数。不跑旧识别器。
/// `--set` 改解码器参数（中英文都改；名字前加 `en.` 或 `zh.` 只改一种语言）。
/// `--dump` 把每笔的答案、上一词和前 10 个候选（含语言模型代价）写成 JSON Lines，给误差分析用。
func runClimb(arguments: [String]) throws {
    var paths: [String] = []
    var sets: [(lang: String?, name: String, value: Double)] = []
    var dumpPath: String?
    var workers = 4
    var useContext = false
    var synthetic = false
    var i = 0
    while i < arguments.count {
        let a = arguments[i]
        switch a {
        case "--context": useContext = true
        case "--synthetic": synthetic = true
        case "--workers":
            i += 1; workers = Int(arguments[i]) ?? workers
        case "--dump":
            i += 1; dumpPath = arguments[i]
        case "--set":
            i += 1
            let kv = arguments[i].split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2, let v = Double(kv[1]) else { print("--set 格式：名=值"); exit(2) }
            var name = kv[0]
            var lang: String?
            if name.hasPrefix("en.") { lang = "EN"; name.removeFirst(3) }
            if name.hasPrefix("zh.") { lang = "中"; name.removeFirst(3) }
            sets.append((lang, name, v))
        default: paths.append(a)
        }
        i += 1
    }
    var strokes = loadSessions(paths).strokes.filter { $0.label != nil }
    if synthetic {
        // 门禁合成集（--perf 的 300 + 300 笔），不带上下文。
        for (lang, language, name, joiner) in [("en", "EN", "words-en", " "), ("zh", "中", "pinyin-zh", "")] {
            for (k, c) in try makePerfStrokes(lang: lang, name: name, joiner: joiner).enumerated() {
                strokes.append(RecordedStroke(file: "synthetic-\(lang)-\(k < 200 ? "sloppy" : "two")", language: language,
                                              points: c.1, times: c.2, label: c.0, recorded: []))
            }
        }
    }
    var decoders: [String: PathDecoder] = [:]
    for (lang, name) in [("EN", "words-en"), ("中", "pinyin-zh")] where strokes.contains(where: { $0.language == lang }) {
        guard let d = try PathDecoder.load(name) else { continue }
        for s in sets where s.lang == nil || s.lang == lang {
            if s.name == "backoff" { d.backoff = s.value; continue }
            guard d.params.set(s.name, s.value) else { print("未知参数 \(s.name)"); exit(2) }
        }
        decoders[lang] = d
    }
    let limit = dumpPath == nil ? 3 : 10
    var results = [[SwipeCandidate]](repeating: [], count: strokes.count)
    let lock = NSLock()
    let start = Date()
    DispatchQueue.concurrentPerform(iterations: workers) { w in
        var local: [(Int, [SwipeCandidate])] = []
        for k in stride(from: w, to: strokes.count, by: workers) {
            let s = strokes[k]
            let ctx = useContext ? s.context : nil
            let r = decoders[s.language]?.recognize(s.points, limit: limit, context: ctx, times: s.times) ?? []
            local.append((k, r))
        }
        lock.withLock { for (k, r) in local { results[k] = r } }
    }
    let elapsed = Date().timeIntervalSince(start)
    for lang in ["EN", "中"] {
        let idx = strokes.indices.filter { strokes[$0].language == lang }
        guard !idx.isEmpty else { continue }
        let top1 = idx.filter { results[$0].first?.text == strokes[$0].label }.count
        let top3 = idx.filter { k in results[k].prefix(3).contains { $0.text == strokes[k].label } }.count
        print("[\(lang)] \(idx.count) 笔：首选 \(top1)，前 3 \(top3)")
    }
    print(String(format: "用时 %.1f 秒（%d 线程）", elapsed, workers))
    if let dumpPath {
        var out = Data()
        for (k, s) in strokes.enumerated() {
            let d = decoders[s.language]
            let ctx = useContext ? s.context : nil
            let cands: [[String: Any]] = results[k].map { c in
                var o: [String: Any] = ["text": c.text, "score": c.score]
                if let lm = d?.debugLanguageCost(units: c.units, context: ctx) { o["lm"] = lm }
                return o
            }
            var o: [String: Any] = ["i": k, "file": s.file, "lang": s.language, "label": s.label!, "cands": cands,
                                    "points": s.points.map { [Double($0.x), Double($0.y)] }, "times": s.times]
            if let ctx { o["context"] = ctx }
            if let lu = s.label.flatMap({ d?.debugLanguageCost(units: $0.split(separator: " ").map(String.init), context: ctx) }) {
                o["label_lm"] = lu
            }
            out.append(try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]))
            out.append(0x0a)
        }
        try out.write(to: URL(fileURLWithPath: dumpPath))
        print("写入 \(dumpPath)")
    }
}

/// 实验用：环境变量 SWIPECHECK_SET="名=值,en.名=值" 改 --perf 里解码器的参数，前缀同 --set。
func applyParamOverrides(_ d: PathDecoder, lang: String) {
    guard let spec = ProcessInfo.processInfo.environment["SWIPECHECK_SET"], !spec.isEmpty else { return }
    for item in spec.split(separator: ",") {
        let kv = item.split(separator: "=", maxSplits: 1).map(String.init)
        guard kv.count == 2, let v = Double(kv[1]) else { print("SWIPECHECK_SET 格式：名=值"); exit(2) }
        var name = kv[0]
        if name.hasPrefix("en.") { guard lang == "EN" else { continue }; name.removeFirst(3) }
        if name.hasPrefix("zh.") { guard lang == "中" else { continue }; name.removeFirst(3) }
        guard d.params.set(name, v) else { print("未知参数 \(name)"); exit(2) }
        print("参数 \(lang) \(name) = \(v)")
    }
}
