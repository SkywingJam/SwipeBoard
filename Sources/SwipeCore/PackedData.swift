import Foundation
import zlib

// 词表和二元组的紧凑格式（App 包里的 *.bin）。仓库里的 Resources/*.txt 是源头，打包时由
// `swipecheck --pack 输入.txt 输出.bin` 生成（scripts/build-app.sh），不进仓库。
//
// 读出来的内容和读文本（Lexicon.loadEntries / loadBigrams）完全一样，读得也快得多（2026-11-28 测，
// 二元组读文本约 390 ms、读紧凑格式约 11 ms）。次数存的是文本里的十进制数字本身（尾数和 10 的指数），
// 还原时只做一次乘或除：尾数和 10 的幂都能用 Double 精确表示，IEEE 运算正确舍入，
// 所以和直接解析文本（也是正确舍入）得到同一个 Double。打包时还会读回来和文本逐条比对。
// 文件末尾是前面所有字节的 CRC-32（4 字节，小端序）。其余整数都是 LEB128 变长无符号数。

package enum PackedChecksum {
    private static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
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
    /// 次数：十进制尾数和指数（加 64 存成 1 字节）。
    mutating func decimal(_ d: (mantissa: UInt64, exp: Int)) { uint(d.mantissa); data.append(UInt8(d.exp + 64)) }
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
    mutating func decimal() throws -> Double {
        let m = try int()
        guard m < 1 << 53, i < p.count else { throw PackedFailure.corrupt }
        let e = Int(p[i]) - 64
        i += 1
        guard abs(e) <= 22 else { throw PackedFailure.corrupt }
        return PackedDecimal.value(UInt64(m), e)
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

enum PackedDecimal {
    /// 10 的 0–22 次方都能用 Double 精确表示。
    private static let pow10: [Double] = (0...22).map { e in (0..<e).reduce(1.0) { r, _ in r * 10 } }

    static func value(_ m: UInt64, _ e: Int) -> Double {
        e >= 0 ? Double(m) * pow10[e] : Double(m) / pow10[-e]
    }

    /// 把 "5.99701e+06"、"174.415"、"12" 这样的十进制数拆成尾数和指数（去掉尾数末尾的 0），
    /// 并确认还原出的 Double 和 Double(文本) 按位相同。尾数要小于 2^53，指数在 ±22 以内。
    static func parse(_ s: Substring) throws -> (mantissa: UInt64, exp: Int) {
        let lower = s.lowercased()
        let mantissaPart: Substring, expPart: Int
        if let eIdx = lower.firstIndex(of: "e") {
            guard let x = Int(lower[lower.index(after: eIdx)...]) else { throw PackedFailure.badCount(String(s)) }
            mantissaPart = lower[..<eIdx]
            expPart = x
        } else {
            mantissaPart = Substring(lower)
            expPart = 0
        }
        let pieces = mantissaPart.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(pieces.count), !pieces[0].isEmpty else { throw PackedFailure.badCount(String(s)) }
        let frac = pieces.count == 2 ? pieces[1] : ""
        let digits = pieces[0] + frac
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let m0 = UInt64(digits) else { throw PackedFailure.badCount(String(s)) }
        var m = m0, trailingZeros = 0
        while m != 0, m % 10 == 0 { m /= 10; trailingZeros += 1 }
        let (e, overflow) = expPart.addingReportingOverflow(trailingZeros - frac.count)
        guard !overflow, (-22...22).contains(e), m < 1 << 53,
              let expected = Double(s), value(m, e).bitPattern == expected.bitPattern else {
            throw PackedFailure.badCount(String(s))
        }
        return (m, e)
    }
}

/// 词表（words-en、pinyin-zh）：“词<TAB>次数[<TAB>提示]”，顺序不变。
/// 格式：“SBLX”加版本号 2；条数 n；n 个词（字节数、UTF-8）；n 个次数；n 个提示（字节数加 1，0 表示没有提示）；CRC。
/// 按列存，zip 压得更好（pinyin-zh 0.90 → 0.73 MB）。
public enum PackedLexicon {
    static let magic: [UInt8] = Array("SBLX".utf8) + [2]

    public static func isPacked(_ data: Data) -> Bool { data.starts(with: magic) }

    /// 文本转成紧凑格式。读文本时会跳过的行（列数、次数不对）在这里直接报错，免得两边结果不同。
    public static func pack(text: String) throws -> Data {
        var rows: [(word: Substring, count: (mantissa: UInt64, exp: Int), hint: Substring?)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard (2...3).contains(parts.count) else { throw PackedFailure.badLine(String(line)) }
            rows.append((parts[0], try PackedDecimal.parse(parts[1]), parts.count > 2 ? parts[2] : nil))
        }
        var w = PackWriter(magic: magic)
        w.int(rows.count)
        for r in rows { w.int(r.word.utf8.count); w.bytes(r.word.utf8) }
        for r in rows { w.decimal(r.count) }
        for r in rows {
            if let h = r.hint { w.int(h.utf8.count + 1); w.bytes(h.utf8) } else { w.int(0) }
        }
        PackedChecksum.append(to: &w.data)
        return w.data
    }

    public static func unpack(_ data: Data) throws -> [(word: String, count: Double, hint: String?)] {
        guard isPacked(data) else { throw PackedFailure.corrupt }
        return try data.withUnsafeBytes { raw in
            var r = PackReader(p: try PackedChecksum.validate(raw, headerSize: magic.count), i: magic.count)
            let n = try r.int()
            guard n <= (r.p.count - r.i) / 5 else { throw PackedFailure.corrupt }
            var words: [String] = []
            words.reserveCapacity(n)
            for _ in 0..<n {
                let length = try r.int()
                guard length > 0 else { throw PackedFailure.corrupt }
                words.append(try r.string(length))
            }
            var counts: [Double] = []
            counts.reserveCapacity(n)
            for _ in 0..<n { counts.append(try r.decimal()) }
            var out: [(word: String, count: Double, hint: String?)] = []
            out.reserveCapacity(n)
            for k in 0..<n {
                let h = try r.int()
                out.append((words[k], counts[k], h == 0 ? nil : try r.string(h - 1)))
            }
            guard r.atEnd else { throw PackedFailure.corrupt }
            return out
        }
    }
}

/// 英文二元组（bigrams-en）：“词1 词2<TAB>次数”。文本 6.0 MB、zip 后 2.4 MB；这个格式约 1.8 MB、zip 后约 1.35 MB。
/// 读出来的词对和次数和读文本一样，只是顺序按词排好（二元组表里没有重复的词对，打包时检查；
/// PathDecoder.setBigrams 的结果和顺序无关）。
///
/// 格式：“SBBG”加版本号 2；
/// - 词数，按字节序排好的词，每个词：和上一个词相同的前缀字节数、其余字节数、其余字节；
/// - 前一个词的组数；每组：前一个词的序号（和上一组的差减 1）、这一组的词对数、
///   每个后一个词的序号（和组内上一个的差减 1）；
/// - 每个词对（顺序同上）的次数，然后是 CRC。
public enum PackedBigrams {
    static let magic: [UInt8] = Array("SBBG".utf8) + [2]

    public static func isPacked(_ data: Data) -> Bool { data.starts(with: magic) }

    /// 文本转成紧凑格式。读文本时会跳过的行、次数不合要求或有重复词对时报错，不悄悄丢掉。
    public static func pack(text: String) throws -> Data {
        var pairs: [(a: String, b: String, count: (mantissa: UInt64, exp: Int))] = []
        var seen = Set<[Substring]>()
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            let words = parts.first?.split(separator: " ") ?? []
            guard parts.count == 2, words.count == 2 else { throw PackedFailure.badLine(String(line)) }
            guard seen.insert(words).inserted else { throw PackedFailure.duplicate(String(parts[0])) }
            pairs.append((String(words[0]), String(words[1]), try PackedDecimal.parse(parts[1])))
        }
        let vocab = Set(pairs.flatMap { [$0.a, $0.b] }).map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
        let index = Dictionary(uniqueKeysWithValues: vocab.enumerated().map { (String(decoding: $1, as: UTF8.self), $0) })
        var w = PackWriter(magic: magic)
        w.int(vocab.count)
        var prev: [UInt8] = []
        for bytes in vocab {
            let shared = zip(prev, bytes).prefix { $0 == $1 }.count
            w.int(shared)
            w.int(bytes.count - shared)
            w.bytes(bytes[shared...])
            prev = bytes
        }
        let sorted = pairs.map { (a: index[$0.a]!, b: index[$0.b]!, count: $0.count) }.sorted { ($0.a, $0.b) < ($1.a, $1.b) }
        var groups: [(a: Int, bs: [Int])] = []
        for p in sorted {
            if groups.last?.a == p.a { groups[groups.count - 1].bs.append(p.b) } else { groups.append((p.a, [p.b])) }
        }
        w.int(groups.count)
        var lastA = -1
        for g in groups {
            w.int(g.a - lastA - 1)
            lastA = g.a
            w.int(g.bs.count)
            var lastB = -1
            for b in g.bs { w.int(b - lastB - 1); lastB = b }
        }
        for p in sorted { w.decimal(p.count) }
        PackedChecksum.append(to: &w.data)
        return w.data
    }

    public static func unpack(_ data: Data) throws -> [(String, String, Double)] {
        guard isPacked(data) else { throw PackedFailure.corrupt }
        return try data.withUnsafeBytes { raw in
            var r = PackReader(p: try PackedChecksum.validate(raw, headerSize: magic.count), i: magic.count)
            let nWords = try r.int()
            guard nWords <= (r.p.count - r.i) / 3 else { throw PackedFailure.corrupt }
            var vocab: [String] = []
            vocab.reserveCapacity(nWords)
            var word: [UInt8] = []
            for _ in 0..<nWords {
                let shared = try r.int()
                guard shared <= word.count else { throw PackedFailure.corrupt }
                let suffix = try r.bytes(r.int())
                guard !suffix.isEmpty, shared == word.count || suffix[0] > word[shared] else { throw PackedFailure.corrupt }
                word.removeSubrange(shared...)
                word.append(contentsOf: suffix)
                vocab.append(String(decoding: word, as: UTF8.self))
            }
            let nGroups = try r.int()
            guard nGroups <= nWords else { throw PackedFailure.corrupt }
            var ids: [(Int, Int)] = []
            var a = -1
            for _ in 0..<nGroups {
                a = try r.orderedIndex(after: a, count: nWords)
                let n = try r.int()
                guard n > 0, n <= nWords, n <= r.p.count - r.i else { throw PackedFailure.corrupt }
                var b = -1
                for _ in 0..<n {
                    b = try r.orderedIndex(after: b, count: nWords)
                    ids.append((a, b))
                }
            }
            var out: [(String, String, Double)] = []
            out.reserveCapacity(ids.count)
            for (a, b) in ids { out.append((vocab[a], vocab[b], try r.decimal())) }
            guard r.atEnd else { throw PackedFailure.corrupt }
            return out
        }
    }

    /// 流式解包：先提供去重排序后的词表，再按组回调 (vocabIndexA, vocabIndexB, count)，避免分配 11.5 MiB 的临时 [(String, String, Double)] 数组。
    package static func unpackIndexed(_ data: Data,
                                      mapVocab: ([String]) -> [Int32],
                                      consume: (_ count: Int, _ next: () throws -> (Int32, Int32, Double)) throws -> Void) throws {
        guard isPacked(data) else { throw PackedFailure.corrupt }
        try data.withUnsafeBytes { raw in
            var r = PackReader(p: try PackedChecksum.validate(raw, headerSize: magic.count), i: magic.count)
            let nWords = try r.int()
            guard nWords <= (r.p.count - r.i) / 3 else { throw PackedFailure.corrupt }
            var vocab: [String] = []
            vocab.reserveCapacity(nWords)
            var word: [UInt8] = []
            for _ in 0..<nWords {
                let shared = try r.int()
                guard shared <= word.count else { throw PackedFailure.corrupt }
                let suffix = try r.bytes(r.int())
                guard !suffix.isEmpty, shared == word.count || suffix[0] > word[shared] else { throw PackedFailure.corrupt }
                word.removeSubrange(shared...)
                word.append(contentsOf: suffix)
                vocab.append(String(decoding: word, as: UTF8.self))
            }
            let mapped = mapVocab(vocab)
            vocab.removeAll(keepingCapacity: false)
            let nGroups = try r.int()
            guard nGroups <= nWords else { throw PackedFailure.corrupt }
            var idsA: [Int32] = []
            var idsB: [Int32] = []
            idsA.reserveCapacity(300_000)
            idsB.reserveCapacity(300_000)
            var a = -1
            for _ in 0..<nGroups {
                a = try r.orderedIndex(after: a, count: nWords)
                let n = try r.int()
                guard n > 0, n <= nWords, n <= r.p.count - r.i else { throw PackedFailure.corrupt }
                let ma = mapped[a]
                var b = -1
                for _ in 0..<n {
                    b = try r.orderedIndex(after: b, count: nWords)
                    idsA.append(ma)
                    idsB.append(mapped[b])
                }
            }
            let total = idsA.count
            var idx = 0
            try consume(total) {
                let ca = idsA[idx], cb = idsB[idx]
                idx += 1
                return (ca, cb, try r.decimal())
            }
            guard r.atEnd else { throw PackedFailure.corrupt }
        }
    }
}
