import Foundation
import CoreGraphics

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
    /// 收到过的触点帧数（调试用，确认回调在工作）。
    private(set) var frameCount = 0

    /// 一次触摸的状态。每块触控板单独记（内建和外接同时连着时，触点帧不能混在一起）。
    private struct Touch {
        var start: Double
        var maxFingers = 0
        var startCentroid: CGPoint?
        var maxDrift: CGFloat = 0
    }
    private var touches: [Int32: Touch] = [:]
    /// 回调可能来自框架的不同线程，状态读写加锁。
    private let lock = NSLock()

    private typealias DeviceCreateList = @convention(c) () -> Unmanaged<CFArray>
    private typealias Callback = @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias RegisterCallback = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    private typealias DeviceStart = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void

    /// 开始监听。返回是否成功加载了框架并找到设备。
    @discardableResult
    func start() -> Bool {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
              let pList = dlsym(h, "MTDeviceCreateList"),
              let pRegister = dlsym(h, "MTRegisterContactFrameCallback"),
              let pStart = dlsym(h, "MTDeviceStart") else { return false }
        let createList = unsafeBitCast(pList, to: DeviceCreateList.self)
        let register = unsafeBitCast(pRegister, to: RegisterCallback.self)
        let startDevice = unsafeBitCast(pStart, to: DeviceStart.self)
        let devices = createList().takeRetainedValue() as [AnyObject]
        deviceCount = devices.count
        for d in devices {
            let ptr = Unmanaged.passUnretained(d).toOpaque()
            register(ptr, { device, data, count, timestamp, _ in
                TrackpadGestures.shared.handle(device: device, data: data, count: Int(count), time: timestamp)
                return 0
            })
            startDevice(ptr, 0)
        }
        return deviceCount > 0
    }

    /// 每个触点结构 96 字节，归一化坐标 (x, y) 在偏移 32、36 处（float）。
    private static let fingerStride = 96

    private func handle(device: Int32, data: UnsafeMutableRawPointer?, count: Int, time: Double) {
        lock.lock()
        defer { lock.unlock() }
        frameCount += 1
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
