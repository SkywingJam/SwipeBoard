import CoreGraphics

package enum Geometry {
    package static func pathLength(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count > 1 else { return 0 }
        var total: CGFloat = 0
        for i in 1..<pts.count { total += pts[i - 1].distance(to: pts[i]) }
        return total
    }

    /// 按弧长等距重采样成 count 个点。
    static func resample(_ pts: [CGPoint], count: Int) -> [CGPoint] {
        guard let first = pts.first else { return [] }
        let total = pathLength(pts)
        guard total > 0, count > 1 else { return Array(repeating: first, count: count) }
        let step = total / CGFloat(count - 1)
        var out = [first]
        var prev = first
        var acc: CGFloat = 0
        var i = 1
        while i < pts.count && out.count < count {
            let cur = pts[i]
            let d = prev.distance(to: cur)
            if d > 0 && acc + d >= step {
                let t = (step - acc) / d
                let q = CGPoint(x: prev.x + t * (cur.x - prev.x), y: prev.y + t * (cur.y - prev.y))
                out.append(q)
                prev = q
                acc = 0
            } else {
                acc += d
                prev = cur
                i += 1
            }
        }
        while out.count < count { out.append(pts[pts.count - 1]) }
        return out
    }
}
