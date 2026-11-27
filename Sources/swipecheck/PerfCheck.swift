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
    m["load_ms"] = Date().timeIntervalSince(t0) * 1000
    m["footprint_mb"] = physFootprintMB()

    for (lang, decoder, name, joiner) in [("en", en, "words-en", " "), ("zh", zh, "pinyin-zh", "")] {
        let entries = try Lexicon.load(from: Lexicon.url(named: name)!)
        let words = entries.prefix(5000).map(\.0).filter { SwipeRecognizer.keyPath(for: $0).count >= 2 }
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
        ms.sort()
        m["\(lang)_decode_p50_ms"] = ms[ms.count / 2]
        m["\(lang)_decode_p95_ms"] = ms[Int(Double(ms.count) * 0.95)]
        m["\(lang)_decode_max_ms"] = ms.last!
        m["\(lang)_top1_pct"] = Double(top1) * 100 / Double(cases.count)
    }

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
