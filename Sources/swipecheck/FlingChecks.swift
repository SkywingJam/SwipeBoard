import Foundation
import SwipeCore

/// 甩出去收起的判断（Fling.judge）。按 App 的调用方式模拟：鼠标停下 Fling.settle 秒时判断一次（还没松手），
/// 松手时再判断一次。轨迹和 --probe-native-drag 一样是 60 Hz 的拖动事件，可以加最后一段减速（模拟真人停住）。
func checkFling() {
    struct Case {
        var name: String
        var dx: CGFloat, dy: CGFloat = 0
        var duration: Double
        var hold: Double
        /// 最后这部分时间里速度线性降到 0（0 表示匀速后突然停）。
        var decel: Double = 0
        var hz: Double = 60
        /// 三指拖移关 / 开时应得的结果（nil 表示留下）。
        var off: Fling.Edge?
        var on: Fling.Edge?
    }
    let cases = [
        Case(name: "慢拖 150pt（1 秒）停 0.3 秒松手", dx: -150, duration: 1.0, hold: 0.3, off: nil, on: nil),
        Case(name: "快甩 400pt（0.12 秒）松手时还在动", dx: -400, duration: 0.12, hold: 0, off: .left, on: .left),
        Case(name: "往右快甩 400pt 松手时还在动", dx: 400, duration: 0.12, hold: 0, off: .right, on: .right),
        Case(name: "快甩 400pt（120 Hz）松手时还在动", dx: -400, duration: 0.12, hold: 0, hz: 120, off: .left, on: .left),
        // 三指拖移开时，匀速后突然停正是“手指离开、事件断掉”的样子，按甩处理（系统要再等约 1 秒才报松手）。
        Case(name: "快甩 400pt 突然停，0.6 秒后才松手", dx: -400, duration: 0.12, hold: 0.6, off: nil, on: .left),
        Case(name: "快甩 400pt 突然停，1 秒后才松手", dx: -400, duration: 0.12, hold: 1.0, off: nil, on: .left),
        Case(name: "快挪 200pt（0.07 秒）停 0.3 秒松手（探针 2b）", dx: 200, duration: 0.07, hold: 0.3, off: nil, on: nil),
        Case(name: "快挪 200pt（0.15 秒）减速停住，停 0.3 秒松手", dx: 200, duration: 0.15, hold: 0.3, decel: 0.5, off: nil, on: nil),
        Case(name: "快甩 400pt（0.2 秒）减速停住，马上松手", dx: -400, duration: 0.2, hold: 0, decel: 0.5, off: nil, on: nil),
        Case(name: "快甩 400pt（0.2 秒）减速停住，停 0.6 秒松手", dx: -400, duration: 0.2, hold: 0.6, decel: 0.5, off: nil, on: nil),
        Case(name: "竖着快拖 300pt 松手时还在动", dx: 30, dy: 300, duration: 0.1, hold: 0, off: nil, on: nil),
        // 开了三指拖移的 Mac 接上鼠标：分不出这次拖动是鼠标还是三指拖移（见 Fling 的说明），一律按三指拖移判断。
        // 鼠标快挪后突然停住、按着不放超过 Fling.settle，会被当成抬手甩出去（已知限制，这里记下现在的行为）。
        Case(name: "鼠标拖动（开了三指拖移）：快挪 400pt 突然停，按住 0.3 秒才松手", dx: -400, duration: 0.12, hold: 0.3, off: nil, on: .left),
    ]
    // 三指拖移开时，探针 2b 那种匀速后突然停和“抬手甩”分不开，不测（真人停住会减速，见减速的用例）。
    let skipOn: Set<String> = ["快挪 200pt（0.07 秒）停 0.3 秒松手（探针 2b）"]

    var total = 0, failed: [String] = []
    for screenWidth in [1512.0, 1920.0] as [CGFloat] {
        let vf = CGRect(x: 0, y: 0, width: screenWidth, height: screenWidth * 0.6)
        for share in [0.25, 0.35, 0.62] as [CGFloat] {
            let w = max(360, (screenWidth * share).rounded(.down)), h = (w * 0.36).rounded()
            let frame = CGRect(x: ((screenWidth - w) / 2).rounded(), y: 20, width: w, height: h)
            let start = CGPoint(x: frame.midX, y: frame.maxY - 6)
            for c in cases {
                for three in [false, true] where !(three && skipOn.contains(c.name)) {
                    let got = simulateFling(c.dx, c.dy, c.duration, c.hold, c.decel, c.hz, start: start, frame: frame, screen: vf, three: three)
                    let want = three ? c.on : c.off
                    total += 1
                    if got != want {
                        failed.append("屏宽 \(Int(screenWidth)) 键盘 \(Int(w)) 三指拖移\(three ? "开" : "关")：\(c.name)，应为 \(want.map { "\($0)" } ?? "留下")，实得 \(got.map { "\($0)" } ?? "留下")")
                    }
                }
            }
        }
    }
    // 三指拖移开时“最后一段速度至少是峰值的 60%”：先快后慢（突然降速后停住），最后一段仍超过速度门槛、惯性也够出边缘，
    // 只靠这条比例规则区分。分段匀速，每段（pt/秒，秒）；降速那段至少 4 个事件间隔，最后一段速度只取它。
    struct Ramp { var name: String; var segments: [(CGFloat, Double)]; var off: Fling.Edge?; var on: Fling.Edge? }
    let ramps = [
        Ramp(name: "先 4000 pt/秒，降到 2000（峰值 50%）后停", segments: [(-4000, 0.1), (-2000, 0.067)], off: .left, on: nil),
        Ramp(name: "先 3600 pt/秒，降到 1980（峰值 55%）后停", segments: [(-3600, 0.1), (-1980, 0.067)], off: .left, on: nil),
        Ramp(name: "先 3600 pt/秒，降到 2340（峰值 65%）后停", segments: [(-3600, 0.1), (-2340, 0.067)], off: .left, on: .left),
        Ramp(name: "往右先 3600 pt/秒，降到 2520（峰值 70%）后停", segments: [(3600, 0.1), (2520, 0.067)], off: .right, on: .right),
    ]
    for screenWidth in [1512.0, 1920.0] as [CGFloat] {
        let vf = CGRect(x: 0, y: 0, width: screenWidth, height: screenWidth * 0.6)
        for share in [0.25, 0.35, 0.62] as [CGFloat] {
            let w = max(360, (screenWidth * share).rounded(.down)), h = (w * 0.36).rounded()
            let frame = CGRect(x: ((screenWidth - w) / 2).rounded(), y: 20, width: w, height: h)
            let start = CGPoint(x: frame.midX, y: frame.maxY - 6)
            for r in ramps {
                var track = [Fling.Sample(start, 1000)]
                var x = start.x, t = 1000.0
                for (v, d) in r.segments {
                    let n = Int((d * 60).rounded())
                    for _ in 0..<n { x += v / 60; t += 1.0 / 60; track.append(Fling.Sample(CGPoint(x: x, y: start.y), t)) }
                }
                for three in [false, true] {
                    let got = judgeAsApp(track, hz: 60, hold: 0, start: start, frame: frame, screen: vf, three: three)
                    let want = three ? r.on : r.off
                    total += 1
                    if got != want {
                        failed.append("屏宽 \(Int(screenWidth)) 键盘 \(Int(w)) 三指拖移\(three ? "开" : "关")：\(r.name)，应为 \(want.map { "\($0)" } ?? "留下")，实得 \(got.map { "\($0)" } ?? "留下")")
                    }
                }
            }
        }
    }
    for f in failed { print("       \(f)") }
    check(failed.isEmpty, "甩出去判断：\(total) 个用例（屏宽 1512 / 1920，键盘 25% / 35% / 62%，三指拖移关 / 开，含先快后慢的峰值比例），失败 \(failed.count)")
    checkFlingBadInput()
}

/// 坏的输入不能判成甩：时间戳倒序的样本、判断时间早于最后一个样本、测速的两个样本隔得太久（事件丢了）。
private func checkFlingBadInput() {
    let vf = CGRect(x: 0, y: 0, width: 1512, height: 907)
    let frame = CGRect(x: 567, y: 20, width: 378, height: 136)
    let start = CGPoint(x: frame.midX, y: frame.maxY - 6)
    // 慢拖：1 秒 150 pt，60 Hz。
    var slow = [Fling.Sample(start, 1000)]
    for k in 1...60 { slow.append(Fling.Sample(CGPoint(x: start.x - 150 * CGFloat(k) / 60, y: start.y), 1000 + Double(k) / 60)) }
    // 快甩：0.12 秒 400 pt。
    var fast = [Fling.Sample(start, 1000)]
    for k in 1...7 { fast.append(Fling.Sample(CGPoint(x: start.x - 400 * CGFloat(k) / 7, y: start.y), 1000 + 0.12 * Double(k) / 7)) }
    var failed: [String] = []
    func expectNone(_ name: String, _ track: [Fling.Sample], now: Double) {
        for three in [false, true] {
            let v = Fling.judge(track: track, startMouse: start, startFrame: frame, screen: vf,
                                now: now, released: true, threeFingerDrag: three)
            if v.edge != nil { failed.append("\(name)（三指拖移\(three ? "开" : "关")）判成了甩：\(v.note)") }
        }
    }
    // 1. 慢拖后多出一个时间戳倒序的尾点（跳了 300 pt）：丢掉它，按慢拖判断。
    var reversed = slow
    reversed.append(Fling.Sample(CGPoint(x: slow.last!.p.x - 300, y: start.y), slow.last!.t - 0.005))
    expectNone("慢拖后尾点时间戳倒序", reversed, now: slow.last!.t + 0.03)
    // 2. 松手时间早于最后一个样本。
    expectNone("松手时间早于尾点", fast, now: fast.last!.t - 0.05)
    // 3. 只有两个点，隔 200 毫秒（中间的事件丢了，算不出松手时的速度）。
    let two = [Fling.Sample(start, 1000), Fling.Sample(CGPoint(x: start.x - 400, y: start.y), 1000.2)]
    expectNone("只有两个点、间隔 200 毫秒", two, now: two.last!.t + 0.03)
    // 4. 快甩，但最后一段两个样本隔了 80 毫秒。
    var gap = Array(fast.dropLast())
    gap.append(Fling.Sample(CGPoint(x: gap.last!.p.x - 160, y: start.y), gap.last!.t + 0.08))
    expectNone("最后一段样本间隔 80 毫秒", gap, now: gap.last!.t + 0.03)
    for f in failed { print("       \(f)") }
    check(failed.isEmpty, "甩出去判断的坏输入（倒序时间戳、松手早于尾点、采样间隔过长）：4 组 × 三指拖移关 / 开，失败 \(failed.count)")
    // 对照：同样的快甩、正常的松手时间要判成甩（上面不判不是因为轨迹本身不够快）。
    let ok = Fling.judge(track: fast, startMouse: start, startFrame: frame, screen: vf,
                         now: fast.last!.t + 0.03, released: true, threeFingerDrag: false).edge
    check(ok == .left, "甩出去判断的坏输入：对照组（同样的快甩，正常松手）判成向左收起")
}

/// 生成轨迹并按 App 的方式调用 Fling.judge，返回收起的方向（nil 表示留下）。
private func simulateFling(_ dx: CGFloat, _ dy: CGFloat, _ duration: Double, _ hold: Double, _ decel: Double, _ hz: Double,
                           start: CGPoint, frame: CGRect, screen: CGRect, three: Bool) -> Fling.Edge? {
    // 速度先匀速，最后 decel 部分线性降到 0；s(u) 是走过的比例。
    let d = decel, area = (1 - d) + d / 2
    func s(_ u: Double) -> Double {
        if u <= 1 - d { return u / area }
        let x = u - (1 - d)
        return ((1 - d) + x - x * x / (2 * d)) / area
    }
    let t0 = 1000.0
    let steps = max(2, Int(duration * hz))
    var track = [Fling.Sample(start, t0)]
    for k in 1...steps {
        let u = s(Double(k) / Double(steps))
        track.append(Fling.Sample(CGPoint(x: start.x + dx * u, y: start.y + dy * u), t0 + duration * Double(k) / Double(steps)))
    }
    return judgeAsApp(track, hz: hz, hold: hold, start: start, frame: frame, screen: screen, three: three)
}

/// 按 App 的方式判断一条轨迹：三指拖移开时鼠标停下 Fling.settle 秒判断一次，松手时再判断一次。
private func judgeAsApp(_ track: [Fling.Sample], hz: Double, hold: Double,
                        start: CGPoint, frame: CGRect, screen: CGRect, three: Bool) -> Fling.Edge? {
    let last = track.last!.t
    // 松手：最后一个事件后再过一个事件间隔和 hold，加上每 30 毫秒查一次松手的最坏延迟。
    let release = last + 1 / hz + hold + 0.03
    func judge(_ now: Double, released: Bool) -> Fling.Edge? {
        Fling.judge(track: track, startMouse: start, startFrame: frame, screen: screen,
                    now: now, released: released, threeFingerDrag: three).edge
    }
    if release - last > Fling.settle, let e = judge(last + Fling.settle, released: false) { return e }
    return judge(release, released: true)
}
