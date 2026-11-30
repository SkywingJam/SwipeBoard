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

    private struct API {
        let createList: DeviceCreateList
        let register: RegisterCallback
        let unregister: RegisterCallback
        let start: DeviceStart
        let stop: DeviceStop
    }
    private var api: API?
    /// 正在监听的设备（留着引用，重取时先停掉旧的）。
    private var devices: [AnyObject] = []
    private var notifyPort: IONotificationPortRef?
    private var rescanWork: DispatchWorkItem?
    /// 有设备启动失败时还能自动重试几次（设备刚接上、刚唤醒时可能还没准备好）。
    private var retriesLeft = 0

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
        api = API(createList: unsafeBitCast(pList, to: DeviceCreateList.self),
                  register: unsafeBitCast(pRegister, to: RegisterCallback.self),
                  unregister: unsafeBitCast(pUnregister, to: RegisterCallback.self),
                  start: unsafeBitCast(pStart, to: DeviceStart.self),
                  stop: unsafeBitCast(pStop, to: DeviceStop.self))
        // 先挂上通知再取设备：两步之间接上的触控板，要么在取到的列表里，要么会发通知，不会漏掉。
        watchDevices()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRescan()
        }
        rescan()
        return deviceCount > 0
    }

    /// 停掉旧设备，重新取设备列表并启动。deviceCount 只算启动成功的。
    private func rescan() {
        guard let api else { return }
        // 先停再注销回调：停下来之后框架不会再读回调表。
        for d in devices {
            let ptr = Unmanaged.passUnretained(d).toOpaque()
            _ = api.stop(ptr)
            api.unregister(ptr, Self.callback)
        }
        lock.lock()
        touches.removeAll()
        lock.unlock()
        var started: [AnyObject] = []
        var failed = false
        for d in api.createList().takeRetainedValue() as [AnyObject] {
            let ptr = Unmanaged.passUnretained(d).toOpaque()
            api.register(ptr, Self.callback)
            if api.start(ptr, 0) == 0 {
                started.append(d)
            } else {
                api.unregister(ptr, Self.callback)
                failed = true
            }
        }
        devices = started
        deviceCount = started.count
        if failed, retriesLeft > 0 {
            retriesLeft -= 1
            scheduleRescan(after: 2, resetRetries: false)
        }
    }

    /// 等设备稳定一下再重取（一次重连会连着发几条通知）。
    private func scheduleRescan(after delay: Double = 1, resetRetries: Bool = true) {
        if resetRetries { retriesLeft = 3 }
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rescan() }
        rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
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

    /// 每个触点结构 96 字节，归一化坐标 (x, y) 在偏移 32、36 处（float）。
    private static let fingerStride = 96

    private func handle(device: UInt, data: UnsafeMutableRawPointer?, count: Int, time: Double) {
        lock.lock()
        defer { lock.unlock() }
        frames += 1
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
