import Foundation
import CoreGraphics
import IOKit
import AppKit

/// 用私有框架 MultitouchSupport 读触控板的原始触点，识别“四指轻点”。
///
/// 系统的四指手势都是滑动（切换桌面、调度中心），轻点没有被占用。
/// 私有框架用 dlopen 动态加载：找不到或接口变了，这个功能就不工作，不影响其他部分。
/// 这也是以后做“触控板直接对应键盘”要用的基础。
final class TrackpadGestures {
    static let shared = TrackpadGestures()

    /// 识别到四指轻点（在主线程调用）。
    var onFourFingerTap: (() -> Void)?
    private(set) var deviceCount = 0
    /// 收到过的触点帧数（调试用，确认回调在工作；加锁读写）。
    var frameCount: Int { lock.lock(); defer { lock.unlock() }; return frames }
    private var frames = 0

    /// 一次触摸的状态。每块触控板单独记（内建和外接同时连着时，触点帧不能混在一起），按设备指针区分。
    private struct Touch {
        var start: Double
        var maxFingers = 0
        var startCentroid: CGPoint?
        var maxDrift: CGFloat = 0
    }
    private var touches: [UInt: Touch] = [:]
    /// 回调可能来自框架的不同线程，状态读写加锁。
    private let lock = NSLock()

    private typealias DeviceCreateList = @convention(c) () -> Unmanaged<CFArray>
    /// 回调参数：设备、触点数组、触点数、时间戳、帧号。
    private typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias RegisterCallback = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    private typealias DeviceStart = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    private typealias DeviceStop = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias DeviceIsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool

    /// 用到的设备接口。正式运行时是私有框架的函数和 IOKit；`--check-logic` 换成假的（TrackpadChecks）。
    struct API {
        var createList: () -> [AnyObject]
        var register: (UnsafeMutableRawPointer) -> Void
        var unregister: (UnsafeMutableRawPointer) -> Void
        var start: (UnsafeMutableRawPointer) -> Int32
        var stop: (UnsafeMutableRawPointer) -> Int32
        /// 系统里登记的触控设备（AppleMultitouchDevice）有几个。
        var services: () -> Int
        /// 只给调试探针区分内建、外接；框架里找不到就是 nil。
        var isBuiltIn: ((UnsafeMutableRawPointer) -> Bool)?
    }
    private var api: API?
    /// 延迟执行（检查里换成手动推进的假时钟）。
    var schedule: (Double, DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    /// 调试（--probe-gesture 连续记录）：每次重取设备记一行。
    var log: ((String) -> Void)?
    /// 正在监听的设备（留着引用，重取时先停掉旧的）。
    private var devices: [AnyObject] = []
    private var notifyPort: IONotificationPortRef?
    private var rescanWork: DispatchWorkItem?
    /// 设备没起来时还能自动重试几次（设备刚接上、刚唤醒、刚开机时可能还没准备好）。
    private var retriesLeft = 0
    private static let retries = 3
    /// 调试：按设备记帧数（只在探针打开时记，加锁读写）。停掉之后还送来的帧单独记（stale）。
    private var countPerDevice = false
    private var deviceFrames: [UInt: Int] = [:]
    private var staleFrames = 0
    private var stoppedDevices: Set<UInt> = []
    /// 调试：每块设备的名字（builtin / external / devN），设备停掉后还留着，给它停掉前的帧用（主线程）。
    private var deviceNames: [UInt: String] = [:]

    init(api: API? = nil) { self.api = api }

    private static let callback: Callback = { device, data, count, timestamp, _ in
        TrackpadGestures.shared.handle(device: UInt(bitPattern: device), data: data, count: Int(count), time: timestamp)
        return 0
    }

    /// 开始监听（主线程调用）。返回是否成功加载了框架、有触控板在工作。
    ///
    /// MTDeviceCreateList 只返回当时连着的设备。蓝牙触控板休眠后重连、新接上触控板之后，旧句柄收不到触点
    /// （2026-11-30 四指轻点失灵，原因是 Magic Trackpad 在启动后重连过）。所以触控板接上、断开、电脑唤醒时
    /// 都重新取一遍设备。
    @discardableResult
    func start() -> Bool {
        guard api == nil else { return deviceCount > 0 }
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
              let pList = dlsym(h, "MTDeviceCreateList"),
              let pRegister = dlsym(h, "MTRegisterContactFrameCallback"),
              let pUnregister = dlsym(h, "MTUnregisterContactFrameCallback"),
              let pStart = dlsym(h, "MTDeviceStart"),
              let pStop = dlsym(h, "MTDeviceStop") else { return false }
        let createList = unsafeBitCast(pList, to: DeviceCreateList.self)
        let register = unsafeBitCast(pRegister, to: RegisterCallback.self)
        let unregister = unsafeBitCast(pUnregister, to: RegisterCallback.self)
        let start = unsafeBitCast(pStart, to: DeviceStart.self)
        let stop = unsafeBitCast(pStop, to: DeviceStop.self)
        let isBuiltIn = dlsym(h, "MTDeviceIsBuiltIn").map { unsafeBitCast($0, to: DeviceIsBuiltIn.self) }
        api = API(createList: { createList().takeRetainedValue() as [AnyObject] },
                  register: { register($0, Self.callback) },
                  unregister: { unregister($0, Self.callback) },
                  start: { start($0, 0) },
                  stop: { stop($0) },
                  services: Self.serviceCount,
                  isBuiltIn: isBuiltIn.map { f in { f($0) } })
        // 先挂上通知再取设备：两步之间接上的触控板，要么在取到的列表里，要么会发通知，不会漏掉。
        watchDevices()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRescan(reason: "wake")
        }
        begin()
        return deviceCount > 0
    }

    /// 第一次取设备。开机自启时设备可能还没准备好，和接上、唤醒时一样给重试次数。
    func begin() {
        retriesLeft = Self.retries
        rescan(reason: "start")
    }

    /// 停掉旧设备，重新取设备列表并启动。deviceCount 只算启动成功的。
    private func rescan(reason: String) {
        guard let api else { return }
        // 先停再注销回调：停下来之后框架不会再读回调表。
        for d in devices {
            let ptr = Unmanaged.passUnretained(d).toOpaque()
            _ = api.stop(ptr)
            api.unregister(ptr)
        }
        lock.lock()
        touches.removeAll()
        if countPerDevice { stoppedDevices.formUnion(devices.map(Self.key)) }
        lock.unlock()
        var started: [AnyObject] = []
        var failed = false
        let list = api.createList()
        lock.lock()
        stoppedDevices.subtract(list.map(Self.key))   // 新句柄可能和旧的地址相同
        lock.unlock()
        for d in list {
            let ptr = Unmanaged.passUnretained(d).toOpaque()
            api.register(ptr)
            if api.start(ptr) == 0 {
                started.append(d)
            } else {
                api.unregister(ptr)
                failed = true
            }
        }
        devices = started
        deviceCount = started.count
        if log != nil {
            for (i, d) in started.enumerated() {
                let ptr = Unmanaged.passUnretained(d).toOpaque()
                deviceNames[Self.key(d)] = api.isBuiltIn.map { $0(ptr) ? "builtin" : "external" } ?? "dev\(i)"
            }
        }
        // 系统里登记的触控设备比启动成功的多：有设备还没进列表（刚接上、刚唤醒时可能这样）或没启动成功，过一会儿再试。
        // 真断开的设备系统里也没了，不重试；没有触控板时两边都是 0，也不重试。
        let expected = api.services()
        let retry = (failed || started.count < expected) && retriesLeft > 0
        log?("rescan reason=\(reason) listed=\(list.count) started=\(started.count) failed=\(failed) services=\(expected) retry=\(retry) retriesLeft=\(retriesLeft)")
        if retry {
            retriesLeft -= 1
            scheduleRescan(after: 2, resetRetries: false, reason: "retry")
        }
    }

    /// 等设备稳定一下再重取（一次重连会连着发几条通知）。
    func scheduleRescan(after delay: Double = 1, resetRetries: Bool = true, reason: String = "notify") {
        if resetRetries { retriesLeft = Self.retries }
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rescan(reason: reason) }
        rescanWork = work
        schedule(delay, work)
    }

    /// 系统里登记的触控设备数（AppleMultitouchDevice，和下面的通知同一类）。读不到时当 0：退回到只看启动失败。
    private static func serviceCount() -> Int {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &it) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(it) }
        var n = 0
        while case let obj = IOIteratorNext(it), obj != 0 { n += 1; IOObjectRelease(obj) }
        return n
    }

    /// 触控板（AppleMultitouchDevice）接上或断开时通知。
    private func watchDevices() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        // commonModes：菜单打开、拖动窗口时也照常收到。
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let rc = IOServiceAddMatchingNotification(port, type, IOServiceMatching("AppleMultitouchDevice"), { _, it in
                TrackpadGestures.drain(it)
                TrackpadGestures.shared.scheduleRescan()
            }, nil, &iterator)
            // 清空已有的匹配项，通知才会开始工作（接着就取设备，不用另外重取）。
            if rc == KERN_SUCCESS { Self.drain(iterator) }
        }
    }

    private static func drain(_ it: io_iterator_t) {
        while case let obj = IOIteratorNext(it), obj != 0 { IOObjectRelease(obj) }
    }

    // MARK: - 调试探针（--probe-gesture，PROBE_GESTURE_WATCH）

    /// 系统里登记的触控设备数。
    var serviceCount: Int { api?.services() ?? 0 }

    private static func key(_ d: AnyObject) -> UInt { UInt(bitPattern: Unmanaged.passUnretained(d).toOpaque()) }

    /// 开始、停止按设备记帧数（主线程调用），清空计数。设备名留着（只在探针运行时增加，很少）。
    func trackDeviceFrames(_ on: Bool) {
        lock.lock()
        countPerDevice = on
        deviceFrames = [:]; staleFrames = 0; stoppedDevices = []
        lock.unlock()
    }

    /// 上次取之后每块设备收到的帧数（主线程调用），如 `builtin:+120,external:+0`。
    /// 内建、外接靠 MTDeviceIsBuiltIn 区分（找不到就按序号）；设备停掉之后还送来的帧记作 stale。
    func takeDeviceFrames() -> String {
        lock.lock()
        let counts = deviceFrames, stale = staleFrames
        deviceFrames = [:]; staleFrames = 0
        lock.unlock()
        var parts: [(name: String, n: Int)] = devices.map { (deviceNames[Self.key($0)] ?? "?", 0) }
        for (k, n) in counts {
            let name = deviceNames[k] ?? "?"
            if let i = parts.firstIndex(where: { $0.name == name }) { parts[i].n += n } else { parts.append((name, n)) }
        }
        if stale > 0 { parts.append(("stale", stale)) }
        return parts.isEmpty ? "-" : parts.map { "\($0.name):+\($0.n)" }.joined(separator: ",")
    }

    /// 每个触点结构 96 字节，归一化坐标 (x, y) 在偏移 32、36 处（float）。
    private static let fingerStride = 96

    /// 一帧触点（框架的线程调用；检查里直接调）。
    func handle(device: UInt, data: UnsafeMutableRawPointer?, count: Int, time: Double) {
        lock.lock()
        defer { lock.unlock() }
        frames += 1
        if countPerDevice {
            if stoppedDevices.contains(device) { staleFrames += 1 } else { deviceFrames[device, default: 0] += 1 }
        }
        var centroid = CGPoint.zero
        if let data, count > 0 {
            for i in 0..<count {
                let base = data + i * Self.fingerStride
                centroid.x += CGFloat(base.load(fromByteOffset: 32, as: Float.self))
                centroid.y += CGFloat(base.load(fromByteOffset: 36, as: Float.self))
            }
            centroid.x /= CGFloat(count)
            centroid.y /= CGFloat(count)
        }
        if count > 0 {
            var t = touches[device] ?? Touch(start: time)
            t.maxFingers = max(t.maxFingers, count)
            // 手指数到 4 时记下位置，之后算移动了多远。
            if count == 4 {
                if let s = t.startCentroid {
                    t.maxDrift = max(t.maxDrift, hypot(centroid.x - s.x, centroid.y - s.y))
                } else {
                    t.startCentroid = centroid
                }
            }
            touches[device] = t
            return
        }
        // 这块触控板上的手指全部抬起：判断是不是四指轻点。
        guard let t = touches.removeValue(forKey: device) else { return }
        if t.maxFingers == 4, time - t.start < 0.3, t.startCentroid != nil, t.maxDrift < 0.04 {
            DispatchQueue.main.async { self.onFourFingerTap?() }
        }
    }
}
