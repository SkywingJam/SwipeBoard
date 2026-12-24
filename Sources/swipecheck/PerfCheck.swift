import Foundation
import CoreGraphics
import SwipeCore

/// `swipecheck --perf [--json 输出文件]`：性能和准确率的快速检测，给 scripts/perf-check.py 用。
///
/// 用固定种子生成的轨迹（每次完全一样），所以准确率只在算法或词表变了时才会变；
/// 耗时会受机器负载影响，阈值要留余量。
func runPerf(jsonPath: String?) throws {
    var m: [String: Double] = [:]

    // 启动：建中英文解码器（含二元组），和 App 启动时一样。
    let t0 = Date()
    guard let en = try PathDecoder.load("words-en"), let zh = try PathDecoder.load("pinyin-zh") else {
        print("找不到词表"); exit(1)
    }
    applyParamOverrides(en, lang: "EN")
    applyParamOverrides(zh, lang: "中")
    m["load_ms"] = Date().timeIntervalSince(t0) * 1000
    m["footprint_mb"] = physFootprintMB()

    // App 包里的 *.bin 是打包时算好的数组（FlatImage）：比较读文本和从文件加载的耗时（各 3 遍取最快的一遍），
    // 下面每笔都和用文本建的比，结果（文字、单元、提示、分数）必须一模一样。
    let urls = ["words-en", "pinyin-zh", "bigrams-en"].map { Lexicon.url(named: $0)! }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try en.lexiconImage.data.write(to: folder.appendingPathComponent("words-en.bin"))
    try zh.lexiconImage.data.write(to: folder.appendingPathComponent("pinyin-zh.bin"))
    try en.bigramImage!.data.write(to: folder.appendingPathComponent("bigrams-en.bin"))
    // App 实际走的加载路径占多少内存：另起进程量，这个进程里已经有从文本建的解码器了。
    let profile = Process(), profileJSON = folder.appendingPathComponent("profile.json")
    profile.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    profile.arguments = ["--load-profile", folder.path, "--json", profileJSON.path]
    profile.standardOutput = FileHandle.nullDevice
    try profile.run()
    profile.waitUntilExit()
    guard profile.terminationStatus == 0,
          let loaded = try JSONSerialization.jsonObject(with: Data(contentsOf: profileJSON)) as? [String: Double],
          let dirty = loaded["loaded_dirty_mb"] else { throw CocoaError(.fileReadCorruptFile) }
    m["app_load_dirty_mb"] = dirty
    func loadPacked(_ name: String) throws -> PathDecoder {
        let d = try Lexicon.loadDecoder(named: name, resourceDirectory: folder, sourceDirectory: nil)
        if name == "words-en" { try Lexicon.installBigrams(named: "bigrams-en", into: d, resourceDirectory: folder, sourceDirectory: nil) }
        return d
    }
    var txtMs = Double.infinity, packedMs = Double.infinity
    var mismatch = 0
    for round in 0..<3 {
        var s = Date()
        let te = try Lexicon.loadEntries(from: urls[0]), tz = try Lexicon.loadEntries(from: urls[1]), tb = try Lexicon.loadBigrams(from: urls[2])
        txtMs = min(txtMs, Date().timeIntervalSince(s) * 1000)
        s = Date()
        let pe = try loadPacked("words-en"), pz = try loadPacked("pinyin-zh")
        packedMs = min(packedMs, Date().timeIntervalSince(s) * 1000)
        if round == 0 { mismatch = lexiconMismatch(pe, te) + lexiconMismatch(pz, tz) + bigramMismatch(pe, tb, te) }
    }
    m["resources_txt_ms"] = txtMs
    m["resources_packed_ms"] = packedMs
    let enPacked = try loadPacked("words-en"), zhPacked = try loadPacked("pinyin-zh")
    applyParamOverrides(enPacked, lang: "EN")
    applyParamOverrides(zhPacked, lang: "中")
    for id in 0..<en.unitCount {
        let w = en.unit(at: id).text
        if en.nextWords(after: w, limit: 8) != enPacked.nextWords(after: w, limit: 8) { mismatch += 1 }
    }

    for (lang, decoder, name, joiner) in [("en", en, "words-en", " "), ("zh", zh, "pinyin-zh", "")] {
        let cases = try makePerfStrokes(lang: lang, name: name, joiner: joiner)
        // 预热，不计时。
        for c in cases.prefix(20) { _ = decoder.recognize(c.1, limit: 3, context: nil, times: c.2) }
        var ms: [Double] = []
        var top1 = 0
        for c in cases {
            let s = Date()
            let r = decoder.recognize(c.1, limit: 3, context: nil, times: c.2)
            ms.append(Date().timeIntervalSince(s) * 1000)
            if r.first?.text == c.0 { top1 += 1 }
        }
        // 用紧凑格式建的解码器：没有上下文和（英文）有上下文（用到二元组，上一笔的最后一个词）都要一样。
        let packedDecoder = lang == "en" ? enPacked : zhPacked
        for (k, c) in cases.enumerated() {
            let context = lang == "en" && k > 0 ? cases[k - 1].0.split(separator: " ").last.map(String.init) : nil
            for ctx in Set([nil, context]) where decoder.recognize(c.1, limit: 3, context: ctx, times: c.2)
                != packedDecoder.recognize(c.1, limit: 3, context: ctx, times: c.2) { mismatch += 1 }
        }
        ms.sort()
        m["\(lang)_decode_p50_ms"] = ms[ms.count / 2]
        m["\(lang)_decode_p95_ms"] = ms[Int(Double(ms.count) * 0.95)]
        m["\(lang)_decode_max_ms"] = ms.last!
        m["\(lang)_top1_pct"] = Double(top1) * 100 / Double(cases.count)
    }

    m["packed_mismatch"] = Double(mismatch)

    for (k, v) in m.sorted(by: { $0.key < $1.key }) { print(String(format: "%-22@ %8.1f", k as NSString, v)) }
    if let jsonPath {
        let data = try JSONSerialization.data(withJSONObject: m, options: [.sortedKeys, .prettyPrinted])
        try data.write(to: URL(fileURLWithPath: jsonPath))
    }
}

/// 本进程的物理内存占用（MB），和“活动监视器”里的“内存”一列同一个口径。
func physFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

struct PackMismatch: Error, CustomStringConvertible {
    let count: Int
    var description: String { "打包后读回来和文本不一样：\(count) 处" }
}

/// 把一份资源打包写到 dst，再读回来核对，返回不一样的条数（见 --pack）。文本里有不合法的行时报错。
func pack(_ src: URL, to dst: URL) throws -> Int {
    if src.pathExtension == "json" {
        let data = try PackedChinese.pack(json: src)
        try data.write(to: dst)
        return try PackedChinese.mismatch(data, json: src)
    }
    let text = try String(contentsOf: src, encoding: .utf8)
    if src.lastPathComponent.hasPrefix("bigrams") {
        let words = try Lexicon.strictEntries(String(contentsOf: src.deletingLastPathComponent().appendingPathComponent("words-en.txt"), encoding: .utf8))
        let rows = try Lexicon.strictBigrams(text)
        let built = PathDecoder(entries: words, joiner: " ")
        built.setBigrams(rows)
        guard let image = built.bigramImage else { throw PackedFailure.corrupt }
        try image.data.write(to: dst)
        let mapped = PathDecoder(entries: words, joiner: " ")
        try mapped.setBigrams(image: FlatImage(contentsOf: dst, kind: .bigrams))
        return bigramMismatch(mapped, rows, words)
    }
    let rows = try Lexicon.strictEntries(text)
    let joiner = src.lastPathComponent == "words-en.txt" ? " " : ""
    try PathDecoder(entries: rows, joiner: joiner).lexiconImage.data.write(to: dst)
    return lexiconMismatch(try PathDecoder(image: FlatImage(contentsOf: dst, kind: .lexicon), joiner: joiner), rows)
}

/// 解码器里的词表和文本不同的条数：逐条按顺序比较词、代价（按位）、提示。不合法或重复的词会被解码器跳过，也算不同。
func lexiconMismatch(_ d: PathDecoder, _ rows: [(word: String, count: Double, hint: String?)]) -> Int {
    let total = rows.reduce(0) { $0 + $1.count }
    return abs(d.unitCount - rows.count) + zip(0..<d.unitCount, rows).filter { id, row in
        let u = d.unit(at: id)
        return u.text != row.word || u.hint != row.hint || u.cost.bitPattern != (-log(row.count / total)).bitPattern
    }.count
}

/// 解码器里的二元组和文本不同的条数：代价按位比较。重复的词对、词表里没有的词也算不同。
func bigramMismatch(_ d: PathDecoder, _ rows: [(String, String, Double)], _ words: [(word: String, count: Double, hint: String?)]) -> Int {
    let counts = Dictionary(words.map { ($0.word, $0.count) }, uniquingKeysWith: { a, _ in a })
    return abs(d.bigramCount - rows.count) + rows.filter { a, b, c in
        guard let n = counts[a] else { return true }
        return d.bigramCost(a, b)?.bitPattern != (-log(min(1, c / n))).bitPattern
    }.count
}

/// 性能门禁和旧新版解码对比用同一批固定轨迹。
func makePerfStrokes(lang: String, name: String, joiner: String) throws -> [(String, [CGPoint], [Double])] {
    // 合成集抽样用的词单固定在 perf/synthetic-words-*.txt（第一次运行时从当时词表的前 5000 个生成）：
    // 以前每次从当前词表抽，改词表就换了一批样本，前后数字不能比（2026-11-28 清理缩写时 75.0% → 69.3% 就是这样）。
    // 词单里的词后来从词表删掉了，就会认不出来，算错（删词的真实代价）。
    let frozen = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../perf/synthetic-words-\(lang).txt").standardizedFileURL
    let words: [String]
    if let text = try? String(contentsOf: frozen, encoding: .utf8) {
        words = text.split(separator: "\n").map(String.init)
    } else {
        let entries = try Lexicon.load(from: Lexicon.url(named: name)!)
        words = entries.prefix(5000).map(\.0).filter { SwipeRecognizer.keyPath(for: $0).count >= 2 }
        try words.joined(separator: "\n").write(to: frozen, atomically: true, encoding: .utf8)
    }
    let common = Array(words.prefix(300))
    var rng = SeededRandom(seed: lang == "en" ? 101 : 202)
    var cases: [(String, [CGPoint], [Double])] = []
    // 200 个单词（带冲过头和手抖）+ 100 个一笔两词（规整）。每个点按 8 毫秒一个配上时间。
    for _ in 0..<200 {
        let w = words[Int.random(in: 0..<words.count, using: &rng)]
        let p = SwipeSynth.path(for: w, noise: 0.2, sloppy: true, rng: &rng)
        cases.append((w, p, p.indices.map { Double($0) * 8 }))
    }
    for _ in 0..<100 {
        let a = common[Int.random(in: 0..<common.count, using: &rng)]
        let b = common[Int.random(in: 0..<common.count, using: &rng)]
        let p = SwipeSynth.path(for: a + b, noise: 0.25, rng: &rng)
        cases.append((a + joiner + b, p, p.indices.map { Double($0) * 8 }))
    }
    return cases
}
