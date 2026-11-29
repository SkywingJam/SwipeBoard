import AppKit
import SwipeCore

/// 滑动轨迹（彗星尾，见 TrailView）的检查，`--check-logic` 里跑。时间用假时钟，结果每次一样。
extension AppLogicChecks {
    static func checkTrail() {
        let life = TrailView.life
        let hw: CGFloat = 20   // 圆头直径

        // 1. 收尖：直线匀速 0.2 秒（都在时间窗里），半宽从尾到头单调变粗，尾端约 0，头是 hw / 2。
        do {
            let pts = (0...40).map { CGPoint(x: CGFloat($0) * 10, y: 100) }
            let ts = (0...40).map { Double($0) * 0.005 }
            for (rel, name) in [(nil, "按着"), (Optional(0.2), "刚松手")] as [(Double?, String)] {
                let s = TrailView.cometSpine(points: pts, times: ts, releasedAt: rel, now: 0.2, headWidth: hw)
                let mono = zip(s, s.dropFirst()).allSatisfy { $1.half >= $0.half - 1e-9 }
                check(s.count > 10 && mono && s.first!.half < 0.01 && abs(s.last!.half - hw / 2) < 1e-6,
                      "轨迹收尖（\(name)）：\(s.count) 个点，半宽单调变粗 \(mono)，尾端 \(s.first.map { String(format: "%.3f", $0.half) } ?? "-")、头 \(s.last.map { String(format: "%.2f", $0.half) } ?? "-")")
            }
        }

        // 2. 时间窗：1000 pt/秒匀速滑 1 秒，只画最近 0.28 秒（x ≥ 720）；2000 pt/秒时尾巴长一倍。
        do {
            func tail(speed: CGFloat) -> (spineStart: CGFloat, box: CGRect) {
                let pts = (0...120).map { CGPoint(x: CGFloat($0) * speed / 120, y: 300) }
                let ts = (0...120).map { Double($0) / 120 }
                let s = TrailView.cometSpine(points: pts, times: ts, releasedAt: nil, now: 1, headWidth: hw)
                let box = TrailView.cometPath(points: pts, times: ts, releasedAt: nil, now: 1, headWidth: hw)?.boundingBoxOfPath ?? .null
                return (s.first?.p.x ?? -1, box)
            }
            let slow = tail(speed: 1000), fast = tail(speed: 2000)
            let cut = 1000 * CGFloat(1 - life)
            check(abs(slow.spineStart - cut) < 0.5 && slow.box.minX >= cut - 0.5 && abs(slow.box.maxX - (1000 + hw / 2)) < 0.5,
                  String(format: "轨迹只画最近 %.2f 秒：尾端 x %.1f（应为 %.0f），路径范围 x %.1f–%.1f", life, slow.spineStart, cut, slow.box.minX, slow.box.maxX))
            let lenSlow = 1000 - slow.spineStart, lenFast = 2000 - fast.spineStart
            check(abs(lenFast / lenSlow - 2) < 0.02, String(format: "轨迹长度按时间算：快一倍尾巴长一倍（%.0f / %.0f pt）", lenFast, lenSlow))
        }

        // 3. 松手：圆头缩小、尾巴缩向终点，0.3 秒后路径为空、定时器停掉。
        do {
            var t = 10.0
            let v = TrailView()
            v.clock = { t }
            v.headWidth = hw
            v.begin(at: CGPoint(x: 0, y: 100))
            for i in 1...30 { t += 1.0 / 120; v.add(CGPoint(x: CGFloat(i) * 8, y: 100)) }
            let fullLen = v.layerPath?.boundingBoxOfPath.width ?? 0
            v.release()
            let animating = v.isAnimating
            t += 0.1
            v.refresh()
            let mid = v.layerPath?.boundingBoxOfPath ?? .null
            let shrinking = v.layerPath != nil && mid.height < hw - 1 && mid.width < fullLen - 1 && abs(mid.maxX - (240 + mid.height / 2)) < 0.5
            check(animating && shrinking && v.isAnimating,
                  String(format: "松手 0.1 秒：圆头缩小（高 %.1f < %.0f）、尾巴变短（宽 %.1f < %.1f）、定时器开着 %@", mid.height, hw, mid.width, fullLen, "\(v.isAnimating)"))
            t += 0.2
            v.refresh()
            check(v.layerPath == nil && !v.isAnimating, "松手 0.3 秒：路径为空 \(v.layerPath == nil)，定时器已停 \(!v.isAnimating)")
        }

        // 4. 按着不动：尾巴缩没，只剩圆头（直径 hw，圆心在最后一个点），定时器停掉；再动一下又开。
        do {
            var t = 20.0
            let v = TrailView()
            v.clock = { t }
            v.headWidth = hw
            v.begin(at: CGPoint(x: 50, y: 50))
            for i in 1...12 { t += 1.0 / 120; v.add(CGPoint(x: 50 + CGFloat(i) * 6, y: 50)) }
            let movingAnimating = v.isAnimating
            t += 0.5
            v.refresh()
            let b = v.layerPath?.boundingBoxOfPath ?? .null
            let headOnly = abs(b.width - hw) < 0.5 && abs(b.height - hw) < 0.5 && abs(b.midX - 122) < 0.5 && abs(b.midY - 50) < 0.5
            check(movingAnimating && headOnly && !v.isAnimating,
                  String(format: "按着不动只剩圆头：范围 %.1f × %.1f、圆心 (%.1f, %.1f)，定时器已停 %@", b.width, b.height, b.midX, b.midY, "\(!v.isAnimating)"))
            t += 0.01
            v.add(CGPoint(x: 130, y: 50))
            check(v.isAnimating, "按着不动后再滑：定时器重新开")
        }

        // 5. 自交（画圈 1.3 圈，圆头比圈还粗）：nonzero 填充下中心线上和两侧的点都在路径里（不出空洞）。
        //    对照：同一条路径按 even-odd 算会有空洞，说明这条轨迹确实大量重叠，这项检查能发现填充方向不一致的问题。
        do {
            let n = 80
            let pts = (0...n).map { i -> CGPoint in
                let a = Double(i) / Double(n) * 2.6 * .pi
                return CGPoint(x: 200 + 30 * cos(a), y: 200 + 30 * sin(a))
            }
            let ts = (0...n).map { Double($0) / Double(n) * 0.2 }
            let spine = TrailView.cometSpine(points: pts, times: ts, releasedAt: nil, now: 0.2, headWidth: 40)
            guard let path = TrailView.cometPath(points: pts, times: ts, releasedAt: nil, now: 0.2, headWidth: 40) else {
                check(false, "自交的轨迹：没有路径")
                return
            }
            var probes: [CGPoint] = []
            for i in spine.indices where spine[i].half > 1 {
                let a = spine[max(0, i - 1)].p, b = spine[min(spine.count - 1, i + 1)].p
                let l = max(hypot(b.x - a.x, b.y - a.y), 1e-6)
                let nx = -(b.y - a.y) / l, ny = (b.x - a.x) / l
                for f: CGFloat in [-0.9, -0.5, 0, 0.5, 0.9] {
                    probes.append(CGPoint(x: spine[i].p.x + nx * spine[i].half * f, y: spine[i].p.y + ny * spine[i].half * f))
                }
            }
            let holes = probes.filter { !path.contains($0, using: .winding) }.count
            let evenOddHoles = probes.filter { !path.contains($0, using: .evenOdd) }.count
            check(probes.count > 200 && holes == 0 && evenOddHoles > 0,
                  "自交的轨迹不出空洞：\(probes.count) 个采样点，nonzero 漏掉 \(holes) 个（对照 even-odd 漏掉 \(evenOddHoles) 个）")
            // 每个子路径（梯形、圆）方向一致：按顶点和控制点算的面积都为正。圆很密时方向反了的梯形会被圆盖住，
            // 上面的采样查不出来，这里直接查。
            var areas: [CGFloat] = []
            var poly: [CGPoint] = []
            func flush() {
                if poly.count > 2 {
                    var a: CGFloat = 0
                    for i in poly.indices { let p = poly[i], q = poly[(i + 1) % poly.count]; a += p.x * q.y - q.x * p.y }
                    areas.append(a / 2)
                }
                poly = []
            }
            path.applyWithBlock { e in
                let el = e.pointee
                switch el.type {
                case .moveToPoint: flush(); poly.append(el.points[0])
                case .addLineToPoint: poly.append(el.points[0])
                case .addQuadCurveToPoint: poly += [el.points[0], el.points[1]]
                case .addCurveToPoint: poly += [el.points[0], el.points[1], el.points[2]]
                case .closeSubpath: flush()
                @unknown default: break
                }
            }
            flush()
            let wrong = areas.filter { $0 <= 0 }.count
            check(areas.count > 100 && wrong == 0, "轨迹的子路径方向一致：\(areas.count) 个子路径，面积不为正的 \(wrong) 个")
        }

        // 6. 键盘里：点击不画轨迹；滑动有轨迹、松手后在缩；收起时清空并停掉定时器。
        do {
            let controller = InputController(sink: TrailNullSink(), languages: [Language(label: "EN", kind: .english, recognizer: TrailNoRecognizer())])
            let view = KeyboardView(controller: controller)
            view.frame = CGRect(x: 0, y: 0, width: 1000, height: KeyboardView.height(forWidth: 1000).rounded())
            let trail = view.trailViewForCheck
            let g = KeyboardLayout.keys(for: .letters).first { $0.label == "g" }!.center
            view.beginForBench(units: [g])
            view.endForBench(unit: g)
            check(trail.layerPath == nil && !trail.isAnimating, "点击不画轨迹")
            view.beginForBench(units: [g])
            for i in 1...10 { view.moveForBench(unit: CGPoint(x: g.x + CGFloat(i) * 0.3, y: g.y)) }
            let swiping = trail.layerPath != nil
            view.endForBench(unit: CGPoint(x: g.x + 3, y: g.y))
            check(swiping && trail.layerPath != nil && trail.isAnimating, "滑动有轨迹，松手后还在缩（定时器开着）")
            view.releaseForHide()
            check(trail.layerPath == nil && !trail.isAnimating, "收起时清空轨迹、停掉定时器")
        }
    }

    private final class TrailNoRecognizer: StrokeRecognizer {
        func recognize(_ points: [CGPoint], limit: Int, context: String?, times: [Double]?) -> [SwipeCandidate] { [] }
    }

    private final class TrailNullSink: TextSink {
        func insert(_ text: String) {}
        func deleteBackward(_ count: Int) {}
        func pressReturn() {}
        func moveCursor(by steps: Int) {}
        func deleteWords(_ count: Int) {}
        func extendSelectionByWords(_ delta: Int) {}
        func collapseSelection() {}
        func deleteSelection() {}
        func undo() {}
        func redo() {}
    }
}
