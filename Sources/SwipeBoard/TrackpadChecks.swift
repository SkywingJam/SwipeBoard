import AppKit

/// 触控板设备恢复（TrackpadGestures 重取设备）的检查，`--check-logic` 里跑。
/// 私有框架和 IOKit 换成假的（设备列表、启动结果、系统登记数都由检查决定），延迟执行换成手动推进，结果每次一样。
extension AppLogicChecks {
    static func checkTrackpad() {
        /// 假设备：指针就是这个对象。
        final class Dev { let name: String; init(_ n: String) { name = n } }
        final class Fake {
            var list: [Dev] = []
            var services = 0
            var failing: Set<String> = []
            var ops: [String] = []
            var listCalls = 0
            var pending: [DispatchWorkItem] = []
            var taps = 0
        }
        func name(_ p: UnsafeMutableRawPointer) -> String { Unmanaged<Dev>.fromOpaque(p).takeUnretainedValue().name }
        func ptr(_ d: Dev) -> UInt { UInt(bitPattern: Unmanaged.passUnretained(d).toOpaque()) }
        func make() -> (TrackpadGestures, Fake) {
            let f = Fake()
            let api = TrackpadGestures.API(
                createList: { f.listCalls += 1; return f.list },
                register: { f.ops.append("register \(name($0))") },
                unregister: { f.ops.append("unregister \(name($0))") },
                start: { f.ops.append("start \(name($0))"); return f.failing.contains(name($0)) ? -1 : 0 },
                stop: { f.ops.append("stop \(name($0))"); return 0 },
                services: { f.services },
                isBuiltIn: { name($0) == "A" })
            let g = TrackpadGestures(api: api)
            g.schedule = { _, work in f.pending.append(work) }
            g.onFourFingerTap = { f.taps += 1 }
            return (g, f)
        }
        /// 时间往前走到下一个还没取消的延迟任务，执行它。没有就返回 false。
        func step(_ f: Fake) -> Bool {
            while !f.pending.isEmpty {
                let w = f.pending.removeFirst()
                if !w.isCancelled { w.perform(); return true }
            }
            return false
        }
        /// 一直走到没有延迟任务，返回执行了几次（超过 20 次算停不下来）。
        func drain(_ f: Fake) -> Int {
            var n = 0
            while n <= 20, step(f) { n += 1 }
            return n
        }
        func live(_ f: Fake) -> Int { f.pending.filter { !$0.isCancelled }.count }
        func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }   // 送出排着的四指轻点
        let a = Dev("A"), b = Dev("B")

        // 1. [] → [A]：设备通知到了，但取列表时 A 还没进来；之后没有别的通知。
        do {
            let (g, f) = make()
            g.begin()
            f.services = 1                       // 系统里已经登记了 A
            g.scheduleRescan()
            _ = step(f)
            let afterFirst = g.deviceCount, scans = f.listCalls, queued = live(f)
            f.list = [a]
            _ = drain(f)
            check(scans == 2 && queued == 1 && afterFirst == 0 && g.deviceCount == 1 && live(f) == 0,
                  "列表暂时为空（系统已登记 1 个）：第一次取了列表（共 \(scans) 次）、排了 \(queued) 次重试，重试后启动了 A（第一次 \(afterFirst) 个，最后 \(g.deviceCount) 个），之后没有排着的任务")
        }

        // 2. 冷启动时 A 启动失败，下一次成功。
        do {
            let (g, f) = make()
            f.list = [a]; f.services = 0; f.failing = ["A"]   // 系统登记数设成 0：只靠“启动失败”这一条判断
            g.begin()
            let queued = live(f), first = g.deviceCount
            f.failing = []
            _ = drain(f)
            let unregistered = f.ops.firstIndex(of: "unregister A").map { $0 < f.ops.lastIndex(of: "start A")! } ?? false
            check(first == 0 && queued == 1 && g.deviceCount == 1 && unregistered,
                  "冷启动 A 启动失败：排了 \(queued) 次重试，重试后启动成功（\(g.deviceCount) 个），失败的那次注销了回调 \(unregistered)")
        }

        // 3. [A] → [A,B]：B 的通知到了，但取列表时只有 A；之后没有别的通知。
        do {
            let (g, f) = make()
            f.list = [a]; f.services = 1
            g.begin()
            f.services = 2
            g.scheduleRescan()
            _ = step(f)
            let partial = g.deviceCount, scans = f.listCalls, queued = live(f)
            f.list = [a, b]
            _ = drain(f)
            check(scans == 2 && queued == 1 && partial == 1 && g.deviceCount == 2 && live(f) == 0,
                  "只枚举到一部分（系统已登记 2 个、列表里 1 个）：第一次取了列表（共 \(scans) 次）、排了 \(queued) 次重试，重试后两块都启动（第一次 \(partial) 个，最后 \(g.deviceCount) 个）")
        }

        // 4a. 系统登记了 1 个，列表一直为空：重试 3 次后停下。
        do {
            let (g, f) = make()
            f.services = 1
            g.begin()
            let runs = drain(f)
            check(runs == 3 && f.listCalls == 4 && live(f) == 0,
                  "列表一直为空：重试 \(runs) 次（应为 3）、取列表 \(f.listCalls) 次（应为 4）后停下")
        }

        // 4b. 没有触控板：系统登记 0 个、列表为空，启动和收到通知都不重试。
        do {
            let (g, f) = make()
            g.begin()
            let queuedAtStart = live(f)
            g.scheduleRescan()
            let runs = drain(f)
            check(queuedAtStart == 0 && runs == 1 && f.listCalls == 2,
                  "没有触控板：启动时排了 \(queuedAtStart) 次重试，一条通知只取 \(runs) 次列表（共 \(f.listCalls) 次，应为 2）")
        }

        // 5. [A,B] → [A]：B 真的断开（系统里也没了），停掉 B、不重试。
        do {
            let (g, f) = make()
            f.list = [a, b]; f.services = 2
            g.begin()
            f.list = [a]; f.services = 1; f.ops = []; f.listCalls = 0
            g.scheduleRescan()
            let runs = drain(f)
            let stoppedB = f.ops.contains("stop B") && f.ops.contains("unregister B")
            check(g.deviceCount == 1 && runs == 1 && stoppedB,
                  "B 真的断开：剩 \(g.deviceCount) 个、取列表 \(runs) 次（不重试）、B 停掉并注销 \(stoppedB)")
        }

        // 6. 连续多条通知：合成一次；重试中途又来通知，重试次数重新算，但仍有上限。
        do {
            let (g, f) = make()
            f.list = [a]; f.services = 1
            g.begin()
            f.listCalls = 0
            for _ in 0..<5 { g.scheduleRescan() }
            let runs = drain(f)
            check(runs == 1 && f.listCalls == 1, "连着 5 条通知：只取 \(f.listCalls) 次列表")

            f.services = 2                       // B 登记了但一直进不了列表
            g.scheduleRescan()
            _ = step(f)                          // 第一次取，排了重试
            g.scheduleRescan()                   // 重试前又来一条通知
            let after = drain(f)
            check(after == 4, "重试中又来通知：之后共取 \(after) 次列表（1 次 + 3 次重试）后停下")
        }

        // 7. 重取设备时还没抬手：旧设备迟到的抬手帧不算一次轻点；重取之后正常的轻点照常触发。
        do {
            let (g, f) = make()
            f.list = [a]; f.services = 1
            g.begin()
            g.handle(device: ptr(a), data: nil, count: 4, time: 10.0)
            let a2 = Dev("A2")                   // 重取后框架给的是新句柄
            f.list = [a2]
            g.scheduleRescan()
            _ = step(f)
            g.handle(device: ptr(a), data: nil, count: 0, time: 10.1)
            pump()
            let lateTaps = f.taps
            g.handle(device: ptr(a2), data: nil, count: 4, time: 20.0)
            g.handle(device: ptr(a2), data: nil, count: 0, time: 20.1)
            pump()
            check(lateTaps == 0 && f.taps == 1,
                  "重取设备时没抬手：旧设备迟到的抬手触发 \(lateTaps) 次（应为 0），之后在新设备上轻点触发 \(f.taps - lateTaps) 次（应为 1）")
        }

        // 8. 探针按设备记帧：断开前的帧算在断开的那块上，停掉之后才送来的才算 stale；关掉后不再记。
        do {
            let (g, f) = make()
            g.log = { _ in }
            g.trackDeviceFrames(true)
            f.list = [a, b]; f.services = 2
            g.begin()
            g.handle(device: ptr(a), data: nil, count: 1, time: 1)
            g.handle(device: ptr(b), data: nil, count: 1, time: 1)
            g.handle(device: ptr(b), data: nil, count: 1, time: 1.01)
            f.list = [a]; f.services = 1
            g.scheduleRescan()
            _ = step(f)
            let beforeStop = g.takeDeviceFrames()
            g.handle(device: ptr(b), data: nil, count: 0, time: 1.1)   // B 停掉之后迟到的帧
            let late = g.takeDeviceFrames()
            g.trackDeviceFrames(false)
            g.handle(device: ptr(a), data: nil, count: 1, time: 2)
            let off = g.takeDeviceFrames()
            check(beforeStop == "builtin:+1,external:+2" && late == "builtin:+0,stale:+1" && off == "builtin:+0",
                  "探针按设备记帧：断开前 \(beforeStop)（应为 builtin:+1,external:+2），停掉后 \(late)（应为 builtin:+0,stale:+1），关掉后 \(off)")
        }
    }
}
