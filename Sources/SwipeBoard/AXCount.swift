import AppKit

/// 调试：数后台发出的跨进程辅助功能调用（`--probe-ax-count`）。只有打开探针时才记，平时只多一次布尔判断。
///
/// 键的写法：`ax.<来源>.<调用>` 是一次跨进程调用（读属性、批量读、问能不能改、按范围取位置）；
/// `event.<名字>` 是触发它们的事件（焦点变化、密码框重读等），用来算“每次焦点变化平均几次调用”。
/// 来源：`follow`（跟着输入框读焦点元素）、`follow.focused`（换 App 时读焦点元素）、`secure.learning`（学用词前的密码框判断）、
/// `secure.daily`（日常记录的密码框判断）、`fullscreen`（全屏检测）、`probe`（--probe-focus）。
enum AXCount {
    static var enabled = false
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]

    // 先判断开关再拼键：关着时不做字符串处理。
    static func call(_ site: String, _ what: String) { if enabled { add("ax.\(site).\(what)") } }
    static func event(_ name: String) { if enabled { add("event.\(name)") } }

    private static func add(_ key: String) {
        lock.lock(); counts[key, default: 0] += 1; lock.unlock()
    }

    static func snapshot() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    /// 写成纯文本：总数、按来源合计、每一项。
    static func report(elapsed: Double, extra: String) -> String {
        let c = snapshot()
        let ax = c.filter { $0.key.hasPrefix("ax.") }
        var bySite: [String: Int] = [:]
        for (k, n) in ax {
            let parts = k.split(separator: ".").dropFirst()   // 去掉 ax
            let site = parts.dropLast().joined(separator: ".")
            bySite[site, default: 0] += n
        }
        var s = String(format: "时长 %.1f 秒\n", elapsed) + extra
        s += "跨进程调用合计 \(ax.values.reduce(0, +))\n"
        for (k, n) in bySite.sorted(by: { $0.key < $1.key }) { s += "  来源 \(k) \(n)\n" }
        for (k, n) in c.sorted(by: { $0.key < $1.key }) { s += "\(k) \(n)\n" }
        return s
    }
}
