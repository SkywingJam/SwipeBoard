import AppKit

/// 滑动轨迹，样子仿 iOS 滑动输入的“彗星尾”（2026-11-29 用户选定，见 docs/design/trail-mockups-2026-11-29.html 的方案 E）：
/// - 圆头（宽 headWidth），后面拖一条越来越细、收成尖的尾巴，整条一个半透明颜色，重叠处不变深；
/// - 只画最近 life 秒滑过的部分：滑得快尾巴长，慢下来变短，按着不动只剩圆头；
/// - 松手后尾巴继续按时间缩向终点，圆头同时缩小，life 秒后整条消失。
///
/// CAShapeLayer 填充一条路径，主线程只算路径（显卡画，不在位图上画）。尾巴要随时间变短，所以有可见轨迹、
/// 形状还会变的时候开一个 120 Hz 的定时器更新路径，形状不再变（只剩圆头、或已经消失）就停掉。
///
/// 确定性：路径只由点、点的时间、松手时间和 renderTime（最后一次更新图层时的“现在”）决定。
/// draw(_:)（截图、测速现画）和 drawLayerState（测速比较图层）都用 renderTime，两边结果相同。
final class TrailView: NSView {
    /// 尾巴的时长（秒）：显示最近这么久滑过的部分；松手后这么久整条消失。
    static let life: CFTimeInterval = 0.28

    /// 圆头的直径（视图点）。KeyboardView 按键宽设（unit × 0.38）。
    var headWidth: CGFloat = 8 { didSet { if headWidth != oldValue { refresh() } } }
    /// 轨迹颜色（主题给，自带透明度）。
    var color: NSColor = .white { didSet { shape.fillColor = color.cgColor } }
    /// 时钟。检查里换成假的；截图用假时钟（KeyboardView.freezeTrailClockForSnapshot，按真人速度往前走），每次画得一样。
    var clock: () -> CFTimeInterval = CACurrentMediaTime

    /// 本次滑动的点（视图坐标）和每个点的时间。
    private(set) var points: [CGPoint] = []
    private var times: [CFTimeInterval] = []
    /// 松手的时间；还按着是 nil。
    private var releasedAt: CFTimeInterval?
    /// 最后一次更新图层时用的“现在”。
    private(set) var renderTime: CFTimeInterval = 0
    private var timer: Timer?
    /// 定时器开着（检查用）。
    var isAnimating: Bool { timer != nil }
    /// 图层上现在的路径（检查用）。
    var layerPath: CGPath? { shape.path }

    private var shape: CAShapeLayer { layer as! CAShapeLayer }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        shape.strokeColor = nil
        shape.fillRule = .nonZero
        shape.fillColor = color.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { CAShapeLayer() }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    // MARK: - 输入

    /// 按下：新的一笔，只有一个点（点击不画轨迹，至少两个点才画）。
    func begin(at p: CGPoint) {
        let t = clock()
        points = [p]
        times = [t]
        releasedAt = nil
        update(at: t)
    }

    /// 滑动中追加一个点。
    func add(_ p: CGPoint) {
        let t = clock()
        points.append(p)
        times.append(t)
        update(at: t)
    }

    /// 松手：尾巴和圆头开始缩，life 秒后消失。
    func release() {
        guard releasedAt == nil, !points.isEmpty else { return }
        let t = clock()
        releasedAt = t
        update(at: t)
    }

    /// 清空（点击、删词、移动光标、收起时取消）。
    func clear() {
        points = []
        times = []
        releasedAt = nil
        update(at: clock())
    }

    /// 截图用：按还没松手的样子画（不改“现在”）。
    func showLiveForSnapshot() {
        releasedAt = nil
        update(at: renderTime)
    }

    /// 按现在的时间重算路径（定时器每次调用；检查里换了假时钟后手动调用）。
    func refresh() { update(at: clock()) }

    private func update(at t: CFTimeInterval) {
        renderTime = t
        shape.path = Self.cometPath(points: points, times: times, releasedAt: releasedAt, now: t, headWidth: headWidth)
        if shapeChanges(at: t) {
            if timer == nil {
                let tm = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in self?.refresh() }
                RunLoop.main.add(tm, forMode: .common)
                timer = tm
            }
        } else if let tm = timer {
            tm.invalidate()
            timer = nil
        }
    }

    /// 过一会儿形状还会变：松手后还没消失；按着时尾巴还没缩完（最后一个点还在时间窗里）。
    private func shapeChanges(at t: CFTimeInterval) -> Bool {
        guard points.count > 1, let last = times.last else { return false }
        if let r = releasedAt { return t - r < Self.life }
        return last > t - Self.life
    }

    // MARK: - 画

    /// 测速比较用：按图层上实际的路径和颜色画（检查图层状态有没有跟上）。
    func drawLayerState() { fill(shape.path, color: shape.fillColor) }

    /// 截图（cacheDisplay）和测速比较走这里：按现在的点和 renderTime 算出路径。
    /// 和 drawLayerState 用同一段填充代码，两边只差在路径、颜色从哪来。
    override func draw(_ dirtyRect: NSRect) {
        fill(Self.cometPath(points: points, times: times, releasedAt: releasedAt, now: renderTime, headWidth: headWidth),
             color: color.cgColor)
    }

    private func fill(_ path: CGPath?, color: CGColor?) {
        guard let path, let color, let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(color)
        ctx.fillPath(using: .winding)
        ctx.restoreGState()
    }

    // MARK: - 形状

    /// 彗星的中心线：从尾尖到圆头的点和每点的半宽。没有可见轨迹时为空。
    /// - 点先平滑（smoothed，和以前的画法一样），再用经过相邻两点中点的二次曲线连起来，曲线按弯曲程度细分成折线；
    /// - 只留时间窗 [now − life, 头] 里的部分，窗口边上按时间比例插出尾端点；
    /// - 还按着时，头的时间是 now（手指停着不动，头一直在最后一个点上），松手后是松手时间；
    /// - 半宽按弧长位置线性变化：尾端 0，头 headWidth / 2 × k（松手后 k 从 1 线性缩到 0）。
    static func cometSpine(points raw: [CGPoint], times: [CFTimeInterval], releasedAt: CFTimeInterval?,
                           now: CFTimeInterval, headWidth: CGFloat) -> [(p: CGPoint, half: CGFloat)] {
        let n = raw.count
        guard n > 1, times.count == n else { return [] }
        let k: CGFloat = releasedAt.map { CGFloat(1 - (now - $0) / life) } ?? 1
        guard k > 0 else { return [] }
        let cutoff = now - life
        let headTime = releasedAt ?? now

        // 时间窗里第一个点；曲线从它前两段开始算（插值要用到窗口外的一点）。
        let f = times.firstIndex { $0 > cutoff } ?? (n - 1)
        let i0 = max(1, f - 2)
        let pts = smoothed(raw, from: i0 - 1)   // 只平滑要用到的点

        var sp: [CGPoint] = []
        var st: [CFTimeInterval] = []
        func addCurve(from a: CGPoint, _ ta: CFTimeInterval, control c: CGPoint, to b: CGPoint, _ tb: CFTimeInterval) {
            // 按弯曲程度细分：分成 m 段折线时偏离曲线最多 |a − 2c + b| / (4m²)，取 m 让它不超过 0.25 pt（直的不分），最多 8 段。
            let dd = hypot(a.x - 2 * c.x + b.x, a.y - 2 * c.y + b.y)
            let m = max(1, min(8, Int(dd.squareRoot().rounded(.up))))
            for j in 1...m {
                let u = CGFloat(j) / CGFloat(m), v = 1 - u
                sp.append(CGPoint(x: v * v * a.x + 2 * v * u * c.x + u * u * b.x,
                                  y: v * v * a.y + 2 * v * u * c.y + u * u * b.y))
                st.append(ta + (tb - ta) * Double(u))
            }
        }
        func mid(_ i: Int) -> (CGPoint, CFTimeInterval) {
            (CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2), (times[i] + times[i + 1]) / 2)
        }
        if n == 2 {
            sp = [pts[0], pts[1]]
            st = [times[0], times[1]]
        } else {
            // 第 i 段曲线（1 ≤ i ≤ n−2）：从第 i−1 段的终点（i = 1 时是第一个点）到 pts[i]、pts[i+1] 的中点，控制点 pts[i]。
            var (a, ta) = i0 == 1 ? (pts[0], times[0]) : mid(i0 - 1)
            sp.append(a)
            st.append(ta)
            for i in i0..<(n - 1) {
                let (b, tb) = mid(i)
                addCurve(from: a, ta, control: pts[i], to: b, tb)
                (a, ta) = (b, tb)
            }
            sp.append(pts[n - 1])
            st.append(times[n - 1])
        }
        if headTime > st[st.count - 1] {
            sp.append(pts[n - 1])
            st.append(headTime)
        }

        // 切掉时间窗外的尾巴，边上插出尾端点。
        guard let j = st.firstIndex(where: { $0 > cutoff }) else { return [] }
        var spine: [CGPoint] = []
        if j > 0 {
            let dt = st[j] - st[j - 1]
            let u = dt > 0 ? CGFloat((cutoff - st[j - 1]) / dt) : 0
            spine.append(CGPoint(x: sp[j - 1].x + (sp[j].x - sp[j - 1].x) * u, y: sp[j - 1].y + (sp[j].y - sp[j - 1].y) * u))
        }
        for q in sp[j...] where spine.last.map({ hypot(q.x - $0.x, q.y - $0.y) > 0.01 }) ?? true { spine.append(q) }

        // 半宽按弧长：尾端 0，头 H。
        let H = headWidth / 2 * k
        var acc: [CGFloat] = [0]
        for i in 1..<max(1, spine.count) {
            acc.append(acc[i - 1] + hypot(spine[i].x - spine[i - 1].x, spine[i].y - spine[i - 1].y))
        }
        let total = acc[acc.count - 1]
        return spine.indices.map { i in (spine[i], total > 0 ? H * acc[i] / total : H) }
    }

    /// 彗星的填充路径：每段一个梯形（用这段自己的法线，总是凸的）；拐角外侧的缝补一个三角形，
    /// 拐得急（超过 15°）补一个圆；头上是圆头。
    /// 所有子路径方向一致（按坐标算面积为正），按 nonzero 规则填充就是并集：自交、重叠处不出空洞，也不变深。
    static func cometPath(points: [CGPoint], times: [CFTimeInterval], releasedAt: CFTimeInterval?,
                          now: CFTimeInterval, headWidth: CGFloat) -> CGPath? {
        let spine = cometSpine(points: points, times: times, releasedAt: releasedAt, now: now, headWidth: headWidth)
        guard let head = spine.last, head.half > 0 else { return nil }
        let path = CGMutablePath()
        func circle(_ p: CGPoint, _ h: CGFloat) {
            path.move(to: CGPoint(x: p.x + h, y: p.y))
            path.addArc(center: p, radius: h, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
            path.closeSubpath()
        }
        /// 加一个凸多边形（3 或 4 个点，按顺序），面积为正（和 clockwise: false 的圆同向）。
        func poly(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint? = nil) {
            let e = d ?? c
            let area = (a.x * b.y - b.x * a.y) + (b.x * c.y - c.x * b.y) + (c.x * e.y - e.x * c.y) + (e.x * a.y - a.x * e.y)
            guard area != 0 else { return }
            if area > 0 {
                path.move(to: a); path.addLine(to: b); path.addLine(to: c); if let d { path.addLine(to: d) }
            } else {
                if let d { path.move(to: d); path.addLine(to: c) } else { path.move(to: c) }
                path.addLine(to: b); path.addLine(to: a)
            }
            path.closeSubpath()
        }
        // 每段的单位法线（向左）。
        var normals: [CGPoint] = []
        normals.reserveCapacity(spine.count)
        for i in 0..<(spine.count - 1) {
            let a = spine[i].p, b = spine[i + 1].p
            let dx = b.x - a.x, dy = b.y - a.y, l = hypot(dx, dy)
            normals.append(l > 0 ? CGPoint(x: -dy / l, y: dx / l) : .zero)
        }
        for i in 0..<(spine.count - 1) {
            let (a, ha) = spine[i], (b, hb) = spine[i + 1], n = normals[i]
            guard n != .zero, ha + hb > 0 else { continue }
            poly(CGPoint(x: a.x + n.x * ha, y: a.y + n.y * ha), CGPoint(x: b.x + n.x * hb, y: b.y + n.y * hb),
                 CGPoint(x: b.x - n.x * hb, y: b.y - n.y * hb), CGPoint(x: a.x - n.x * ha, y: a.y - n.y * ha))
        }
        // 拐角：前后两段的法线不同，外侧留下一个楔形的缝。
        let sharp = cos(15 * CGFloat.pi / 180)
        for i in 1..<max(1, spine.count - 1) {
            let (p, h) = spine[i], n1 = normals[i - 1], n2 = normals[i]
            guard h > 0.05, n1 != .zero, n2 != .zero else { continue }
            let dot = n1.x * n2.x + n1.y * n2.y
            if dot >= 0.99999 { continue }
            if dot < sharp { circle(p, h); continue }
            // 两侧各补一个三角形（内侧那个落在梯形里，不影响），不用判断往哪边拐。
            poly(p, CGPoint(x: p.x + n1.x * h, y: p.y + n1.y * h), CGPoint(x: p.x + n2.x * h, y: p.y + n2.y * h))
            poly(p, CGPoint(x: p.x - n1.x * h, y: p.y - n1.y * h), CGPoint(x: p.x - n2.x * h, y: p.y - n2.y * h))
        }
        circle(head.p, head.half)
        return path
    }

    /// 点的平滑（只影响显示，识别用原始的点）：每个点取前后各 2 个点的平均，去掉手抖和触控板采样的锯齿
    /// （两端的点不动，起点、终点不缩回去；靠近两端时窗口缩小，保持对称）。
    /// from：只平滑这个下标以后的点（前面的点用不到，保持原样）。
    static func smoothed(_ raw: [CGPoint], from: Int = 0) -> [CGPoint] {
        let n = raw.count
        guard n > 4, max(1, from) < n - 1 else { return raw }
        var pts = raw
        for i in max(1, from)..<(n - 1) {
            let k = min(2, i, n - 1 - i)
            var x: CGFloat = 0, y: CGFloat = 0
            for j in (i - k)...(i + k) { x += raw[j].x; y += raw[j].y }
            let c = CGFloat(2 * k + 1)
            pts[i] = CGPoint(x: x / c, y: y / c)
        }
        return pts
    }
}
