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
    for f in failed { print("       \(f)") }
    check(failed.isEmpty, "甩出去判断：\(total) 个用例（屏宽 1512 / 1920，键盘 25% / 35% / 62%，三指拖移关 / 开），失败 \(failed.count)")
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
