import AppKit
import SwipeCore

/// `SwipeBoard --bench-live-preview 输出.json`：实时首选（大屏模式滑动中的气泡）限频前后的对比，离屏、可重复。
///
/// 做法：中英文各取一组固定的词（`perf/synthetic-words-*.txt` 里等间隔取），用合成轨迹（固定种子）按真人速度
/// 每秒 9 个键宽、每秒 120 个移动事件喂给 KeyboardView。时间是虚拟的（SimClock）：后台识别在调用时当场算完，
/// 用这个线程实际花的 CPU 时间当作它在后台跑了多久，到点再把结果送回（期间的移动事件照常处理）。
/// 所以 CPU 占用不受别的进程抢核影响，延迟和真实窗口里的排队方式一样（一个后台队列，一次一个）。
///
/// 每个词滑两遍：A 到最后一个点马上松手（量 CPU、延迟）；B 中途停 0.15 秒、最后停 0.2 秒再松手（查停手补算）。
/// “理想的字”：每个移动事件之后，用到这一点为止的整条轨迹识别一次的结果（和不限频、识别不花时间时气泡该显示的一样）。
/// 结果（每种参数，几轮取中位数）：
/// - previews：每笔识别了几次；cpu_pct：滑动期间（按下到松手）后台识别占一个核的百分比（只算 A）。
/// - changes：每笔气泡的字变了几次（含第一次出现）。
/// - lag_p50_ms / lag_max_ms：理想的字变了之后，气泡多久显示出这个字（只算显示出来了的）；missed：还没显示就又变了的次数。
/// - wrong_pct：滑动期间气泡的字和理想的字不一样的时间占比。
/// - settle_mismatch：停住（B 的两次停顿）时，停顿结束前没有算到停住的那一点，或气泡的字和理想的字不一样的次数，
///   必须为 0；settle_max_ms：停住后多久显示对。
/// - late_starts：松手后还开始了识别的次数，必须为 0；commit_mismatch：松手出的字和第一种参数不一样的笔数，必须为 0。
///
/// 环境变量：LIVE_BENCH_ROUNDS（默认 3，每种参数交替跑几轮）、LIVE_BENCH_CONFIGS（默认 "0:0,33:0.15"，
/// 逗号分隔的“毫秒:键宽”，0 毫秒是不限频）、LIVE_BENCH_WORDS（每种语言几个词，默认 16）。
enum LivePreviewBench {
    /// 虚拟时钟：时间只在 run(until:) 时往前走，到点的定时器按时间、先后执行。
    final class SimClock: PrewarmClock {
        private(set) var t: CFTimeInterval = 1000
        private var timers: [(at: CFTimeInterval, seq: Int, f: () -> Void)] = []
        private var seq = 0
        override func now() -> CFTimeInterval { t }
        override func after(_ delay: Double, _ f: @escaping () -> Void) { seq += 1; timers.append((t + max(0, delay), seq, f)) }
        override var windowless: Bool { true }

        func run(until end: CFTimeInterval) {
            while let i = timers.indices.min(by: { (timers[$0].at, timers[$0].seq) < (timers[$1].at, timers[$1].seq) }),
                  timers[i].at <= end {
                let e = timers.remove(at: i)
                t = max(t, e.at)
                autoreleasepool { e.f() }
            }
            t = max(t, end)
        }
        func runAll() { run(until: t + 60) }
    }

    /// 一笔：每个点相对按下的秒数；pauses 是在哪个点之后停住（点的序号）；release 是松手的时刻。
    struct Stroke {
        let lang: String
        let word: String
        let hold: Bool
        let points: [CGPoint]
        let times: [Double]
        let pauses: [Int]
        let release: Double
    }

    static let speed = 9.0      // 键宽 / 秒
    static let rate = 120.0     // 移动事件 / 秒

    static func makeStroke(lang: String, word: String, hold: Bool, seed: UInt64) -> Stroke? {
        var rng = SeededRandom(seed: seed)
        let raw = SwipeSynth.path(for: word, noise: 0.2, rng: &rng)
        guard raw.count >= 2 else { return nil }
        // 按弧长等距重采样：每个事件走 speed / rate 个键宽。
        let step = CGFloat(speed / rate)
        var pts = [raw[0]]
        var carry: CGFloat = 0
        for i in 1..<raw.count {
            let a = raw[i - 1], b = raw[i]
            let len = a.distance(to: b)
            guard len > 0 else { continue }
            var s = step - carry
            while s <= len {
                let f = s / len
                pts.append(CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f))
                s += step
            }
            carry = len - (s - step)
        }
        if let last = raw.last, pts.last.map({ $0.distance(to: last) > 0.01 }) ?? true { pts.append(last) }
        guard pts.count >= 6 else { return nil }
        var times: [Double] = []
        var pauses: [Int] = []
        var t = 0.0
        let mid = pts.count / 2
        for i in pts.indices {
            times.append(t)
            t += 1 / rate
            if hold, i == mid { pauses.append(i); t += 0.15 }
        }
        var release = times.last! + 1 / rate
        if hold { pauses.append(pts.count - 1); release = times.last! + 0.2 }
        return Stroke(lang: lang, word: word, hold: hold, points: pts, times: times, pauses: pauses, release: release)
    }

    static func words(_ lang: String, count: Int) -> [String] {
        let file = lang == "en" ? "perf/synthetic-words-en.txt" : "perf/synthetic-words-zh.txt"
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
        let all = text.split(whereSeparator: \.isNewline).map(String.init).filter { $0.count >= 3 }
        guard !all.isEmpty else { return [] }
        let stride = max(1, all.count / count)
        return Swift.stride(from: 0, to: all.count, by: stride).prefix(count).map { all[$0] }
    }

    struct StrokeResult {
        var previews = 0
        var cpu = 0.0           // 秒
        var duration = 0.0      // 按下到松手，秒
        var changes = 0
        var lags: [Double] = [] // 秒
        var missed = 0
        var wrong = 0.0         // 秒
        var span = 0.0          // 算 wrong 的总时长
        var settleMismatch: [String] = []
        var settle: [Double] = []
        var lateStarts = 0
        var starts: [Double] = [] // 每次开始识别的时刻（相对按下，秒）
    }

    static func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }

    /// 一套键盘：每轮新建，起点状态一样（上下文、Shift），每轮滑同样的词，状态的变化也一样。
    final class Rig {
        let controller: InputController
        let view: KeyboardView
        let sink = Snapshot.RecordingTextSink()
        var recognitions: [(work: () -> [SwipeCandidate], done: ([SwipeCandidate]) -> Void)] = []
        init(languages: [Language], liveTop: Bool = true) {
            controller = InputController(sink: sink, languages: languages)
            view = KeyboardView(controller: controller)
            controller.runRecognition = { [unowned self] work, done in self.recognitions.append((work, done)) }
            view.frame = CGRect(x: 0, y: 0, width: 1070, height: KeyboardView.height(forWidth: 1070).rounded())
            var o = BigScreenOptions()
            o.enabled = true
            o.liveTop = liveTop
            view.bigScreen = o
        }
        func switchTo(_ lang: String) {
            let want: Language.Kind = lang == "en" ? .english : .pinyin
            for _ in 0..<controller.languages.count where controller.language.kind != want {
                controller.tap(KeyboardLayout.keys(for: .letters).first { $0.action == .globe }!)
            }
        }
        func finishRecognitions() {
            while !recognitions.isEmpty {
                let jobs = recognitions
                recognitions = []
                for j in jobs { j.done(j.work()) }
            }
        }
    }

    /// 理想的字：到每个点为止识别一次（前两个点不识别，记 nil）。和气泡用同一个换算（KeyboardView.bubbleText）。
    static func ideal(_ s: Stroke, controller: InputController) -> [String?] {
        let t0: CFTimeInterval = 1000
        let ms = s.times.map { ((t0 + $0) - t0) * 1000 }
        return s.points.indices.map { k in
            guard k >= 2 else { return nil }
            return autoreleasepool { KeyboardView.bubbleText(for: controller.previewWork(Array(s.points[...k]), times: Array(ms[...k]))()) }
        }
    }

    /// 在 rig 上滑一笔，返回统计。ideal 为 nil 时只滑不统计延迟（用于算理想的字之前的预热不需要）。
    static func simulate(_ s: Stroke, rig: Rig, throttle: LivePreviewThrottle, ideal: [String?]) -> StrokeResult {
        let view = rig.view
        let clock = SimClock()
        view.liveClock = clock
        view.livePreviewThrottle = throttle
        var r = StrokeResult()
        let t0 = clock.t
        var released = false
        var shown: [(t: Double, text: String?)] = [(0, nil)]
        // 送达的识别结果各算到第几个点、什么时候送达（查停手后最后的位置算了没有）。
        var delivered: [(t: Double, count: Int)] = []
        func record() {
            let b = view.bubbleTextForBench
            if b != shown.last!.text { shown.append((clock.t - t0, b)) }
        }
        view.runPreview = { work, done in
            if released { r.lateStarts += 1 }
            r.previews += 1
            r.starts.append(clock.t - t0)
            let count = view.previewedCountForBench
            let c = threadCPU()
            let res = autoreleasepool { work() }
            let d = threadCPU() - c
            r.cpu += d
            clock.after(d) {
                done(res)
                if !released { delivered.append((clock.t - t0, count)); record() }
            }
        }
        view.beginForBench(units: [s.points[0]])
        for k in 1..<s.points.count {
            clock.run(until: t0 + s.times[k])
            autoreleasepool { view.moveForBench(unit: s.points[k]) }
            record()
        }
        clock.run(until: t0 + s.release)
        record()
        released = true
        view.endForBench(unit: s.points.last!)
        rig.finishRecognitions()
        clock.runAll()
        r.duration = s.release
        r.changes = shown.count - 1
        if ProcessInfo.processInfo.environment["LIVE_BENCH_VERBOSE"] != nil {
            print(String(format: "  %@ %@%@：%d 个点 %.2f 秒，识别 %d 次，CPU %.1f ms，换字 %d 次", s.lang, s.word, s.hold ? "（停顿）" : "",
                         s.points.count, s.release, r.previews, r.cpu * 1000, r.changes))
        }

        // 第一个会开始识别的点：滑出 0.6 键宽（KeyboardView.swipeThreshold）、至少 3 个点。
        let e = s.points.indices.first { $0 >= 2 && s.points[$0].distance(to: s.points[0]) > 0.6 } ?? s.points.count
        func shownAt(_ t: Double) -> String? { shown.last { $0.t <= t + 1e-9 }!.text }
        func endOfIdeal(_ k: Int) -> Double { k + 1 < s.times.count ? s.times[k + 1] : s.release }
        // 延迟：理想的字在 k 变成 X，到气泡显示 X。
        var k = e
        while k < s.points.count {
            let x = ideal[k]
            var j = k + 1
            while j < s.points.count, ideal[j] == x { j += 1 }
            let until = j < s.points.count ? s.times[j] : s.release
            let start = s.times[k]
            if shownAt(start) == x { r.lags.append(0) }
            else if let hit = shown.first(where: { $0.t > start && $0.t < until && $0.text == x }) { r.lags.append(hit.t - start) }
            else { r.missed += 1 }
            k = j
        }
        // 字不对的时间：从第一个能识别的点到松手。
        if e < s.points.count {
            var marks = Set(s.times[e...] + shown.map(\.t) + [s.release]).filter { $0 >= s.times[e] && $0 <= s.release }.sorted()
            marks.append(s.release)
            for (a, b) in zip(marks, marks.dropFirst()) where b > a {
                let idx = s.times.lastIndex { $0 <= a + 1e-9 }!
                if shownAt(a) != ideal[idx] { r.wrong += b - a }
            }
            r.span = s.release - s.times[e]
        }
        // 停住：停顿结束时气泡的字要和理想的字一样，记下停住后多久显示对。
        for p in s.pauses where p >= e {
            let end = endOfIdeal(p)
            let want = ideal[p]
            if !delivered.contains(where: { $0.count == p + 1 && $0.t <= end + 1e-9 }) {
                r.settleMismatch.append("\(s.lang) \(s.word) 第 \(p) 点停住：停顿结束前没算到这一点（最后送达的算到第 \((delivered.last { $0.t <= end + 1e-9 }?.count ?? 0) - 1) 点）")
            } else if shownAt(end) != want {
                r.settleMismatch.append("\(s.lang) \(s.word) 第 \(p) 点停住：气泡 \(shownAt(end) ?? "-")，应为 \(want ?? "-")")
            } else {
                let lastChange = shown.last { $0.t <= end + 1e-9 }!.t
                r.settle.append(max(0, lastChange - s.times[p]))
            }
        }
        return r
    }

    struct Config { let label: String; let throttle: LivePreviewThrottle }

    static func configs() -> [Config] {
        let spec = ProcessInfo.processInfo.environment["LIVE_BENCH_CONFIGS"] ?? "0:0,33:0.15"
        return spec.split(separator: ",").compactMap { item in
            let f = item.split(separator: ":").compactMap { Double($0) }
            guard f.count == 2 else { return nil }
            return Config(label: "\(Int(f[0]))ms/\(f[1])", throttle: LivePreviewThrottle(interval: f[0] / 1000, distance: CGFloat(f[1])))
        }
    }

    static func quantile(_ xs: [Double], _ q: Double) -> Double {
        guard !xs.isEmpty else { return -1 }
        let s = xs.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))]
    }

    static func run(path: String) -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        let langs = AppDelegate.loadLanguages()
        guard !langs.isEmpty else { print("读不到词表"); return 1 }
        let env = ProcessInfo.processInfo.environment
        let rounds = Int(env["LIVE_BENCH_ROUNDS"] ?? "") ?? 3
        let perLang = Int(env["LIVE_BENCH_WORDS"] ?? "") ?? 16
        let cfgs = configs()
        guard !cfgs.isEmpty else { print("LIVE_BENCH_CONFIGS 格式不对"); return 1 }
        let langCodes = langs.count >= 2 ? ["en", "zh"] : ["en"]
        if langs.count < 2 { print("只有英文（系统“拼音 - 简体”没启用？），中文不测") }
        var strokes: [Stroke] = []
        for lang in langCodes {
            for (i, w) in words(lang, count: perLang).enumerated() {
                for hold in [false, true] {
                    if let s = makeStroke(lang: lang, word: w, hold: hold, seed: UInt64(1000 + i)) { strokes.append(s) }
                }
            }
        }
        // 词表按当前目录读（要在仓库根目录跑）：某种语言一笔都没有时报错，免得 0 笔也输出“都对”。
        for lang in langCodes where !strokes.contains(where: { $0.lang == lang }) {
            print("\(lang) 没有轨迹：读不到 perf/synthetic-words-\(lang).txt（要在仓库根目录运行）"); return 1
        }
        print("\(strokes.count) 笔（\(langCodes.joined(separator: "、"))，每词 A 马上松手、B 停顿），\(rounds) 轮 × \(cfgs.map(\.label))")

        // 第一遍：算理想的字（每笔开始前的键盘状态和之后每轮一样），同时预热。
        var ideals: [[String?]] = []
        var refCommit = ""
        do {
            let rig = Rig(languages: langs)
            for s in strokes {
                rig.switchTo(s.lang)
                let id = ideal(s, controller: rig.controller)
                ideals.append(id)
                _ = simulate(s, rig: rig, throttle: .off, ideal: id)
            }
            refCommit = rig.sink.text
        }

        struct Round { var cpuPct: [String: Double] = [:]; var previews = 0.0; var changes = 0.0; var lagP50 = 0.0; var lagMax = 0.0
            var missed = 0; var wrongPct = 0.0; var settleMismatch = 0; var settleMax = 0.0; var lateStarts = 0; var commitMismatch = 0 }
        var results: [String: [Round]] = [:]
        var mismatchSamples: [String] = []
        for round in 0..<rounds {
            for c in cfgs {
                let rig = Rig(languages: langs)
                var rs: [(Stroke, StrokeResult)] = []
                for (i, s) in strokes.enumerated() {
                    rig.switchTo(s.lang)
                    rs.append((s, simulate(s, rig: rig, throttle: c.throttle, ideal: ideals[i])))
                }
                var o = Round()
                for lang in langCodes {
                    let a = rs.filter { $0.0.lang == lang && !$0.0.hold }.map(\.1)
                    o.cpuPct[lang] = a.map(\.cpu).reduce(0, +) / max(1e-9, a.map(\.duration).reduce(0, +)) * 100
                }
                let all = rs.map(\.1)
                let a = rs.filter { !$0.0.hold }.map(\.1)
                o.previews = Double(a.map(\.previews).reduce(0, +)) / Double(max(1, a.count))
                o.changes = Double(a.map(\.changes).reduce(0, +)) / Double(max(1, a.count))
                let lags = a.flatMap(\.lags)
                o.lagP50 = quantile(lags, 0.5) * 1000
                o.lagMax = (lags.max() ?? -1) * 1000
                o.missed = a.map(\.missed).reduce(0, +)
                o.wrongPct = a.map(\.wrong).reduce(0, +) / max(1e-9, a.map(\.span).reduce(0, +)) * 100
                o.settleMismatch = all.map(\.settleMismatch.count).reduce(0, +)
                mismatchSamples += all.flatMap(\.settleMismatch).prefix(5)
                o.settleMax = (all.flatMap(\.settle).max() ?? -1) * 1000
                o.lateStarts = all.map(\.lateStarts).reduce(0, +)
                o.commitMismatch = rig.sink.text == refCommit ? 0 : 1
                results[c.label, default: []].append(o)
                let cpu = langCodes.map { String(format: "%@ %.1f%%", $0, o.cpuPct[$0] ?? -1) }.joined(separator: " ")
                print(String(format: "第 %d 轮 %-12@ 识别 %.1f 次/笔  CPU %@  换字 %.2f 次/笔  延迟 p50 %.1f / max %.1f ms  没显示 %d  字不对 %.1f%%  停手不对 %d  停手补算 max %.1f ms  松手后开始 %d  出字不同 %d",
                             round + 1, c.label as NSString, o.previews, cpu as NSString, o.changes, o.lagP50, o.lagMax, o.missed, o.wrongPct,
                             o.settleMismatch, o.settleMax, o.lateStarts, o.commitMismatch))
            }
        }
        for m in Set(mismatchSamples).sorted().prefix(10) { print("  停手不对：\(m)") }

        func med(_ xs: [Double]) -> Double { quantile(xs, 0.5) }
        var out: [String: Any] = [:]
        var failed = false
        for c in cfgs {
            let rs = results[c.label] ?? []
            var m: [String: Any] = [
                "previews_per_stroke": med(rs.map(\.previews)),
                "changes_per_stroke": med(rs.map(\.changes)),
                "lag_p50_ms": med(rs.map(\.lagP50)),
                "lag_max_ms": med(rs.map(\.lagMax)),
                "missed": med(rs.map { Double($0.missed) }),
                "wrong_pct": med(rs.map(\.wrongPct)),
                "settle_mismatch": rs.map(\.settleMismatch).reduce(0, +),
                "settle_max_ms": rs.map(\.settleMax).max() ?? -1,
                "late_starts": rs.map(\.lateStarts).reduce(0, +),
                "commit_mismatch": rs.map(\.commitMismatch).reduce(0, +),
            ]
            for lang in langCodes { m["cpu_\(lang)_pct"] = med(rs.compactMap { $0.cpuPct[lang] }) }
            if (m["settle_mismatch"] as! Int) > 0 || (m["late_starts"] as! Int) > 0 || (m["commit_mismatch"] as! Int) > 0 { failed = true }
            out[c.label] = m
        }
        print(out)
        print(failed ? "FAIL：停手后气泡的字不对、松手后还开始识别，或出字和不限频时不同" : "停手补算、松手、出字都对")
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .prettyPrinted]),
              (try? data.write(to: URL(fileURLWithPath: path))) != nil else { return 1 }
        return failed ? 1 : 0
    }
}
