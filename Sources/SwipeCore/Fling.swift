import Foundation

/// 拖动键盘时是不是“甩出去”（甩到屏幕左右边缘外，收起成贴边小图标）。和系统的窗口吸附一样：
/// 松手（或手指离开）时还在快速移动才算甩，再按惯性看键盘会不会冲出屏幕边缘。
/// 快速挪个位置、中途停住不算（用户要求，2026-11-29）。
///
/// 两种情况：
/// - 没开“三指拖移”：只在松手时判断。松手时离最后一次移动不超过 releaseWindow 秒才算还在动。
/// - 开了“三指拖移”（辅助功能里的触控板设置）：手指抬起后系统要再等近 1 秒才报松手，所以鼠标停下 settle 秒时就判断。
///   这时靠最后一段的速度区分：手指离开时还在快速移动，事件突然断掉，最后一段速度接近峰值，算甩；
///   挪了停住，最后一段会减速到很慢（不到峰值的 peakRatio），不算。
///
/// 开了三指拖移的 Mac 接上鼠标时，鼠标拖动也走“停下就判断”：分不出这一次拖动来自鼠标还是三指拖移
/// （2026-11-29 查过：系统拖动时收到的拖动事件，NSEvent.subtype 和 CGEvent 的 mouseEventSubtype 等字段没有文档说明
/// 能区分触控板合成的拖动，又没法在真机上验证，就不靠它）。所以鼠标快挪后突然停住、按住超过 settle 秒，
/// 会被当成抬手甩出去（swipecheck 里有用例记下这个行为）。拖动日志（SWIPEBOARD_DRAGLOG）记了每次拖动事件的 subtype，
/// 以后有真机数据再看能不能分。
public enum Fling {
    public enum Edge: Equatable { case left, right }

    /// 一个拖动事件：光标位置（屏幕坐标）和时间（秒，系统开机以来）。
    public struct Sample {
        public var p: CGPoint
        public var t: TimeInterval
        public init(_ p: CGPoint, _ t: TimeInterval) { self.p = p; self.t = t }
    }

    /// 横向速度门槛（pt/秒）、整次拖动的最短距离（pt）。
    public static let speed: CGFloat = 1500
    public static let minDistance: CGFloat = 40
    /// 松手时离最后一次移动不超过这么久（秒）才算还在动：约 0.1 秒，加上每 30 毫秒查一次松手的延迟。
    /// 拖动事件约 60 Hz（间隔 17 毫秒），一直在动时这个间隔最多约 17 + 30 毫秒。
    public static let releaseWindow: TimeInterval = 0.12
    /// 最后一段速度取最后这么久（秒）里的位移：60 Hz 下是最后 2 个间隔。取太长（原来 80 毫秒）会把前面快、
    /// 最后慢下来的停住动作也算成快。
    public static let velocityWindow: TimeInterval = 0.04
    /// 三指拖移：鼠标停下多久后判断。
    public static let settle: TimeInterval = 0.08
    /// 三指拖移：停下多久以内松手还按甩判断（系统抬手后约 1 秒才报松手）。
    public static let maxHold: TimeInterval = 1.2
    /// 三指拖移：最后一段速度至少是峰值的这个比例才算甩。
    public static let peakRatio: CGFloat = 0.6
    /// 惯性：键盘按最后一段速度再滑这么久（秒）。超出屏幕边缘自身宽度 1/4（和拖出边缘同一标准）才收起。
    public static let coast: TimeInterval = 0.2
    /// 轨迹保留最近这么久（秒），峰值速度在这里面找。
    public static let trackSpan: TimeInterval = 0.5
    /// 测速的两个相邻事件最多隔这么久（秒）：拖动事件约 17 毫秒一个，隔太久说明中间丢了事件，算不出那时的速度，不算甩。
    public static let maxSampleGap: TimeInterval = 0.05

    public struct Verdict {
        /// 收起的方向；nil 表示不收起。
        public var edge: Edge?
        /// 调试用的说明（写进 SWIPEBOARD_DRAGLOG）。
        public var note: String
    }

    /// 输入：光标轨迹、拖动开始时的光标位置和键盘位置、屏幕可用区域、判断的时间、是不是松手时、是否开了三指拖移。
    /// 时间不递增的事件（时间戳倒序或重复）丢掉；判断时间早于最后一个事件不判。
    public static func judge(track raw: [Sample], startMouse: CGPoint, startFrame: CGRect, screen vf: CGRect,
                             now: TimeInterval, released: Bool, threeFingerDrag: Bool) -> Verdict {
        var track: [Sample] = []
        track.reserveCapacity(raw.count)
        for s in raw where track.last.map({ s.t > $0.t }) ?? true { track.append(s) }
        guard let last = track.last else { return Verdict(edge: nil, note: "没有轨迹") }
        guard now >= last.t else {
            return Verdict(edge: nil, note: String(format: "甩？判断时间早于最后一个事件 %.3f 秒：不判", last.t - now))
        }
        let idle = now - last.t
        let v = velocity(track, at: track.count - 1)
        let peak = track.indices.map { abs(velocity(track, at: $0).dx) }.max() ?? 0
        let moved = hypot(last.p.x - startMouse.x, last.p.y - startMouse.y)
        var note = String(format: "甩？三指拖移%@，%@，停了 %.3f 秒，最后一段速度 %.0f/%.0f，峰值 %.0f，拖了 %.0f",
                          threeFingerDrag ? "开" : "关", released ? "松手" : "停下", idle, v.dx, v.dy, peak, moved)
        if raw.count != track.count { note += "，丢掉 \(raw.count - track.count) 个时间不递增的事件" }
        func no(_ why: String) -> Verdict { Verdict(edge: nil, note: note + "：" + why) }
        if threeFingerDrag {
            guard idle <= maxHold else { return no("停太久") }
            guard abs(v.dx) >= peakRatio * peak else { return no("减速停住") }
        } else {
            guard released else { return no("没松手不判断") }
            guard idle <= releaseWindow else { return no("停住后才松手") }
        }
        guard abs(v.dx) > speed, abs(v.dx) > 2 * abs(v.dy), moved > minDistance else { return no("不够快或不是横向") }
        // 最后位置的键盘（按光标推算，系统拖动时窗口位置的通知太稀），再按速度往前滑。
        let f = startFrame.offsetBy(dx: last.p.x - startMouse.x + v.dx * CGFloat(coast), dy: 0)
        let edge: Edge = v.dx < 0 ? .left : .right
        let out = edge == .left ? f.minX < vf.minX - f.width / 4 : f.maxX > vf.maxX + f.width / 4
        note += String(format: "，滑到左边 %.0f、右边 %.0f", f.minX, f.maxX)
        return out ? Verdict(edge: edge, note: note + "：出边缘") : no("没出边缘")
    }

    /// 第 i 个事件处的速度（pt/秒）：取它之前 velocityWindow 秒内最早的事件到它的位移；窗口里只有它自己时用前一个事件。
    /// 它和前一个事件隔了超过 maxSampleGap 时算不出，当成 0。轨迹的时间要递增（judge 已经去掉了不递增的）。
    static func velocity(_ track: [Sample], at i: Int) -> CGVector {
        guard i > 0, track[i].t - track[i - 1].t <= maxSampleGap else { return .zero }
        var j = i - 1
        while j > 0, track[i].t - track[j - 1].t <= velocityWindow { j -= 1 }
        let dt = CGFloat(track[i].t - track[j].t)
        guard dt > 0.002 else { return .zero }
        return CGVector(dx: (track[i].p.x - track[j].p.x) / dt, dy: (track[i].p.y - track[j].p.y) / dt)
    }

    /// 读“三指拖移”设置（只读，不写）。读不到按没开处理。返回是否开了，以及读到的原始值（写进日志）。
    public static func readThreeFingerDrag() -> (on: Bool, raw: String) {
        let domains = ["com.apple.AppleMultitouchTrackpad", "com.apple.driver.AppleBluetoothMultitouch.trackpad"]
        var on = false, raw: [String] = []
        for d in domains {
            let value = UserDefaults(suiteName: d)?.object(forKey: "TrackpadThreeFingerDrag")
            raw.append("\(d)=\(value.map { "\($0)" } ?? "无")")
            if (value as? NSNumber)?.boolValue == true { on = true }
        }
        return (on, raw.joined(separator: " "))
    }
}
