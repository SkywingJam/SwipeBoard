import Foundation
import zlib

// 打包数据共用的小工具：CRC-32 校验，LEB128 变长无符号数的读写。解码器的 *.bin 见 FlatImage.swift。

package enum PackedChecksum {
    package static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        UInt32(crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
    }

    package static func append(to data: inout Data) {
        var crc = data.withUnsafeBytes { checksum($0) }.littleEndian
        withUnsafeBytes(of: &crc) { data.append(contentsOf: $0) }
    }

    static func validate(_ raw: UnsafeRawBufferPointer, headerSize: Int) throws -> UnsafeBufferPointer<UInt8> {
        let end = raw.count - MemoryLayout<UInt32>.size
        guard end >= headerSize else { throw PackedFailure.corrupt }
        let bytes = UnsafeRawBufferPointer(rebasing: raw[..<end])
        let stored = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: end, as: UInt32.self))
        guard checksum(bytes) == stored else { throw PackedFailure.corrupt }
        return bytes.bindMemory(to: UInt8.self)
    }
}

/// 写紧凑格式用的小工具。
struct PackWriter {
    var data: Data
    init(magic: [UInt8]) { data = Data(magic) }
    mutating func int(_ n: Int) { uint(UInt64(n)) }
    mutating func uint(_ n: UInt64) {
        var n = n
        while n >= 0x80 { data.append(UInt8(n & 0x7f) | 0x80); n >>= 7 }
        data.append(UInt8(n))
    }
    mutating func bytes<S: Sequence>(_ b: S) where S.Element == UInt8 { data.append(contentsOf: b) }
}

/// 读紧凑格式用的小工具：越界或格式不对时抛 PackedFailure.corrupt。
struct PackReader {
    let p: UnsafeBufferPointer<UInt8>
    var i: Int
    var atEnd: Bool { i == p.count }
    mutating func int() throws -> Int {
        var n = 0, shift = 0
        while true {
            guard i < p.count, shift < 63 else { throw PackedFailure.corrupt }
            let b = p[i]
            i += 1
            n |= Int(b & 0x7f) << shift
            if b < 0x80 { return n }
            shift += 7
        }
    }
    mutating func string(_ n: Int) throws -> String {
        // PackWriter 写入 UTF-8，解包前整块核对 CRC。
        String(decoding: try bytes(n), as: UTF8.self)
    }
    mutating func bytes(_ n: Int) throws -> UnsafeBufferPointer<UInt8> {
        guard n >= 0, n <= p.count - i else { throw PackedFailure.corrupt }
        defer { i += n }
        return UnsafeBufferPointer(rebasing: p[i..<(i + n)])
    }

    /// 差值从上一个序号之后起算，先限制在剩余距离内再相加。
    mutating func orderedIndex(after previous: Int, count: Int) throws -> Int {
        let delta = try int()
        let (start, startOverflow) = previous.addingReportingOverflow(1)
        guard !startOverflow, start < count, delta < count - start else { throw PackedFailure.corrupt }
        let (index, overflow) = start.addingReportingOverflow(delta)
        guard !overflow else { throw PackedFailure.corrupt }
        return index
    }
}

public enum PackedFailure: Error, CustomStringConvertible {
    case badLine(String), badCount(String), duplicate(String), corrupt
    public var description: String {
        switch self {
        case .badLine(let l): return "行格式不对：\(l)"
        case .badCount(let c): return "次数不是能精确还原的十进制数：\(c)"
        case .duplicate(let p): return "重复：\(p)"
        case .corrupt: return "紧凑格式的文件损坏或版本不对"
        }
    }
}
