import Foundation

// 解码器的平铺数组在文件里和在内存里是同一种样子（App 包里的 *.bin）。打包时算好前缀树、代价、二元组和后继，
// 运行时只读映射，不用解包、建树、排序；映射的页是干净页，不算进内存占用，系统紧张时直接丢掉，用到再读回来。
// 直接运行源码时读文本，在内存里现建同样的字节，之后走同一条读取路径。
//
// 格式（小端序，数组按 16 字节对齐）：“SBFM”；版本号；CRC-32（第 12 字节到末尾）；种类；所属词表的 CRC（二元组用，词表填 0）；
// 数组个数；每个数组的起点和字节数；各数组。

/// 一份只读的平铺数据。指针在这个对象活着时有效。
package final class FlatImage {
    package enum Kind: UInt32 { case lexicon = 1, bigrams = 2 }

    private static let magic: [UInt8] = Array("SBFM".utf8)
    private static let version: UInt32 = 3
    private static let headerWords = 6

    private let storage: NSData
    private var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: storage.bytes, count: storage.length) }
    package var data: Data { storage as Data }
    /// 本文件的 CRC，二元组靠它认出自己是按哪份词表算的。
    package let checksum: UInt32
    package let owner: UInt32
    private let sections: [Range<Int>]

    /// 映射文件。`mappedIfSafe`：在移动硬盘或网络盘上改成读进内存，免得盘拔掉后访问出错。
    package convenience init(contentsOf url: URL, kind: Kind) throws {
        try self.init(NSData(contentsOf: url, options: .mappedIfSafe), kind: kind)
    }

    package init(_ storage: NSData, kind: Kind) throws {
        self.storage = storage
        let raw = UnsafeRawBufferPointer(start: storage.bytes, count: storage.length)
        func word(_ i: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)) }
        guard raw.count >= Self.headerWords * 4, raw.starts(with: Self.magic), word(1) == Self.version,
              PackedChecksum.checksum(UnsafeRawBufferPointer(rebasing: raw[12...])) == word(2), word(3) == kind.rawValue
        else { throw PackedFailure.corrupt }
        checksum = word(2)
        owner = word(4)
        let n = Int(word(5))
        guard n <= (raw.count / 4 - Self.headerWords) / 2 else { throw PackedFailure.corrupt }
        sections = try (0..<n).map {
            let start = Int(word(Self.headerWords + $0 * 2)), size = Int(word(Self.headerWords + $0 * 2 + 1))
            guard start + size <= raw.count, (Int(bitPattern: raw.baseAddress!) + start) % 16 == 0 else { throw PackedFailure.corrupt }
            return start..<(start + size)
        }
    }

    /// 把几个数组写成同样的字节，放在内存里。
    init(kind: Kind, owner: UInt32 = 0, arrays: [FlatArray]) {
        let header = Self.headerWords * 4 + arrays.count * 8
        var ranges: [Range<Int>] = [], end = header
        for a in arrays {
            let start = (end + 15) & ~15
            end = start + a.byteCount
            ranges.append(start..<end)
        }
        let out = NSMutableData(length: end)!
        let raw = UnsafeMutableRawBufferPointer(start: out.mutableBytes, count: end)
        func put(_ value: UInt32, at i: Int) { raw.storeBytes(of: value.littleEndian, toByteOffset: i * 4, as: UInt32.self) }
        raw.copyBytes(from: Self.magic)
        put(Self.version, at: 1)
        put(kind.rawValue, at: 3)
        put(owner, at: 4)
        put(UInt32(arrays.count), at: 5)
        for (i, (a, r)) in zip(arrays, ranges).enumerated() {
            put(UInt32(r.lowerBound), at: Self.headerWords + i * 2)
            put(UInt32(r.count), at: Self.headerWords + i * 2 + 1)
            a.copy(UnsafeMutableRawBufferPointer(rebasing: raw[r]))
        }
        checksum = PackedChecksum.checksum(UnsafeRawBufferPointer(rebasing: raw[12...]))
        put(checksum, at: 2)
        storage = out
        self.owner = owner
        sections = ranges
    }

    /// 系统紧张时映射的页会被丢掉。用之前请系统一次读回来：都在时约 10 微秒，全不在时 1–2 ms，比识别中一页页地读快得多。
    func prefetch() { madvise(UnsafeMutableRawPointer(mutating: storage.bytes), storage.length, MADV_WILLNEED) }

    func array<T>(_ i: Int, of _: T.Type = T.self) throws -> UnsafeBufferPointer<T> {
        guard i < sections.count, sections[i].count % MemoryLayout<T>.stride == 0 else { throw PackedFailure.corrupt }
        return UnsafeRawBufferPointer(rebasing: bytes[sections[i]]).bindMemory(to: T.self)
    }
}

/// 要写进 FlatImage 的一个数组。
struct FlatArray {
    let byteCount: Int
    let copy: (UnsafeMutableRawBufferPointer) -> Void

    init<T>(_ a: [T]) {
        byteCount = a.count * MemoryLayout<T>.stride
        copy = { out in a.withUnsafeBytes { out.copyMemory(from: $0) } }
    }
}

extension UnsafeBufferPointer {
    /// 和 Array 同名，搜索循环对两种存储写法一样。
    @inline(__always)
    func withUnsafeBufferPointer<R>(_ body: (UnsafeBufferPointer<Element>) throws -> R) rethrows -> R { try body(self) }
}

/// 词表的各数组：前缀树、每个词的代价和文字。只有指针，不带引用（查二元组在搜索里，每次加减引用计数会变慢），
/// 用的人自己留住 FlatImage。
struct LexiconTables {
    let childMasks: UnsafeBufferPointer<UInt32>
    let childBase, packedChildren, unitAt: UnsafeBufferPointer<Int32>
    let unitCosts, unitCounts: UnsafeBufferPointer<Double>
    let textBytes: UnsafeBufferPointer<UInt8>
    let textOffsets: UnsafeBufferPointer<Int32>
    let hintBytes: UnsafeBufferPointer<UInt8>
    let hintOffsets: UnsafeBufferPointer<Int32>

    /// CRC 之后再核对各数组互相对得上：下标都在范围内，读的时候就不用再查边界。
    init(_ image: FlatImage) throws {
        childMasks = try image.array(0)
        childBase = try image.array(1)
        packedChildren = try image.array(2)
        unitAt = try image.array(3)
        unitCosts = try image.array(4)
        unitCounts = try image.array(5)
        textBytes = try image.array(6)
        textOffsets = try image.array(7)
        hintBytes = try image.array(8)
        hintOffsets = try image.array(9)
        let nodes = childMasks.count, units = unitCosts.count
        guard nodes > 0, childBase.count == nodes, unitAt.count == nodes, packedChildren.count == nodes - 1,
              unitCounts.isEmpty || unitCounts.count == units,
              textOffsets.isOffsets(rows: units, end: textBytes.count),
              hintOffsets.isEmpty ? hintBytes.isEmpty : hintOffsets.isOffsets(rows: units, end: hintBytes.count),
              packedChildren.allInside(1..<max(2, nodes)), unitAt.allInside(-1..<units) else { throw PackedFailure.corrupt }
        var next: Int32 = 0, ok = true
        for i in 0..<nodes {
            ok = ok && childBase[i] == next && childMasks[i] >> 26 == 0
            next &+= Int32(childMasks[i].nonzeroBitCount)
        }
        guard ok, next == packedChildren.count else { throw PackedFailure.corrupt }
    }
}

/// 英文二元组和下一词推荐的各数组，编号是所属词表里的词。
struct BigramTables {
    let offsets, targets: UnsafeBufferPointer<Int32>
    let costs: UnsafeBufferPointer<Double>
    let followerOffsets, followerIds: UnsafeBufferPointer<Int32>

    init(_ image: FlatImage, lexicon: FlatImage, units: Int) throws {
        offsets = try image.array(0)
        targets = try image.array(1)
        costs = try image.array(2)
        followerOffsets = try image.array(3)
        followerIds = try image.array(4)
        guard image.owner == lexicon.checksum, !targets.isEmpty, costs.count == targets.count,
              offsets.isOffsets(rows: units, end: targets.count), targets.allInside(0..<units),
              followerOffsets.isOffsets(rows: units, end: followerIds.count), followerIds.allInside(0..<units)
        else { throw PackedFailure.corrupt }
    }
}

private extension UnsafeBufferPointer where Element == Int32 {
    /// rows 行的起止位置：从 0 开始，不减，最后等于 end。
    func isOffsets(rows: Int, end: Int) -> Bool {
        guard count == rows + 1, self[0] == 0, self[rows] == end else { return false }
        var ok = true
        for i in 0..<rows { ok = ok && self[i] <= self[i + 1] }
        return ok
    }

    func allInside(_ range: Range<Int>) -> Bool {
        let low = Int32(range.lowerBound), high = Int32(range.upperBound)
        var ok = true
        for v in self { ok = ok && v >= low && v < high }
        return ok
    }
}
