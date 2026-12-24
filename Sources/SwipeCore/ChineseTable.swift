import Foundation

/// Counts in the source files are encoded as [word, frequency] in rank order.
struct ChineseCount: Decodable, Equatable {
    let word: String
    let count: Int

    init(word: String, count: Int) {
        self.word = word
        self.count = count
    }

    init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        word = try row.decode(String.self)
        count = try row.decode(Int.self)
        guard !word.isEmpty, count >= 0, row.isAtEnd else { throw CocoaError(.fileReadCorruptFile) }
    }
}

typealias ChineseRows = [String: [ChineseCount]]

extension String {
    /// 按字节查表用。同一个字可能有几种写法，String 认为它们相等，这里统一成 NFC。拼音不用转。
    var nfcUTF8: [UInt8] {
        utf8.allSatisfy { $0 < 0x80 } ? Array(utf8) : Array(precomposedStringWithCanonicalMapping.utf8)
    }
}

extension PackWriter {
    /// 表里只收 NFC 写法的字符串，这样才能按字节比较。
    fileprivate mutating func nfc(_ s: String) throws {
        guard s.utf8.elementsEqual(s.nfcUTF8) else { throw PackedFailure.badLine(s) }
        int(s.utf8.count)
        bytes(s.utf8)
    }
}

/// 独立中文和联想用的短语表（phrases、search、extras）：每条是几个词，顺序不变。
/// extras 的一条是拼音加它的补充候选。格式：“SBZP”加版本号 1；条数；每条的词数和各个词（字节数、UTF-8）；CRC。
enum ChineseLists {
    static let magic: [UInt8] = Array("SBZP".utf8) + [1]

    static func load(_ name: String, from directory: URL) throws -> [[String]] {
        let packed = directory.appendingPathComponent(name + ".bin")
        if FileManager.default.fileExists(atPath: packed.path) { return try unpack(Data(contentsOf: packed)) }
        return try rows(json: directory.appendingPathComponent(name + ".json"))
    }

    static func rows(json: URL) throws -> [[String]] {
        let data = try Data(contentsOf: json)
        guard json.lastPathComponent == "extras.json" else { return try JSONDecoder().decode([[String]].self, from: data) }
        return try JSONDecoder().decode([String: [String]].self, from: data).sorted { $0.key < $1.key }.map { [$0.key] + $0.value }
    }

    static func pack(_ rows: [[String]]) throws -> Data {
        var w = PackWriter(magic: magic)
        w.int(rows.count)
        for row in rows {
            w.int(row.count)
            for word in row { try w.nfc(word) }
        }
        PackedChecksum.append(to: &w.data)
        return w.data
    }

    static func unpack(_ data: Data) throws -> [[String]] {
        guard data.starts(with: magic) else { throw PackedFailure.corrupt }
        return try data.withUnsafeBytes { raw in
            var r = PackReader(p: try PackedChecksum.validate(raw, headerSize: magic.count), i: magic.count)
            // 每条、每个词至少占一个字节，先核对条数再按它分配内存。
            func count() throws -> Int {
                let n = try r.int()
                guard n <= r.p.count - r.i else { throw PackedFailure.corrupt }
                return n
            }
            let rows = try (0..<count()).map { _ in try (0..<count()).map { _ in try r.string(r.int()) } }
            guard r.atEnd else { throw PackedFailure.corrupt }
            return rows
        }
    }
}

/// 打包用（swipecheck --pack 中文表.json 输出.bin）：生成紧凑格式，读回来和 JSON 逐条比对。
package enum PackedChinese {
    package static let names = ["rime", "extras", "search", "phrases", "t2ranking", "context", "words"]
    private static let lists: Set<String> = ["extras", "search", "phrases"]

    package static func pack(json: URL) throws -> Data {
        lists.contains(json.deletingPathExtension().lastPathComponent)
            ? try ChineseLists.pack(ChineseLists.rows(json: json)) : try ChineseTable.pack(json: json)
    }

    /// 不同的条数。
    package static func mismatch(_ data: Data, json: URL) throws -> Int {
        guard lists.contains(json.deletingPathExtension().lastPathComponent) else {
            return try ChineseTable(packed: data).mismatch(json: json)
        }
        let a = try ChineseLists.unpack(data), b = try ChineseLists.rows(json: json)
        return abs(a.count - b.count) + zip(a, b).filter { $0 != $1 }.count
    }
}

/// 中文词表（rime、t2ranking、qbqtc、context、words）：键（拼音或上文）到按词频排好的词。
/// context 每行第一项是 "*" 和总次数，words 只有键，用来判断词的边界。
///
/// 数据留在一整块字节里，查到哪一行才读哪一行，常驻内存只有每行的位置。App 包里是打包时生成的 .bin，
/// 直接映射文件。仓库里的 .json 是源头，从源码运行时读它，在内存里转成同样的字节再用，两边走同一套查询。
///
/// 格式：“SBZH”加版本号 1；行数；按字节序排好的键（字节数、UTF-8）；每行的词数和各个词（字节数、UTF-8、次数）；
/// 补全的条数和各条（键、词数，每个词是所在的行号和行内序号）；CRC。整数都是 LEB128。
/// 补全是独立中文给未拼完的音节和双字简拼用的，只有 rime 有。
struct ChineseTable {
    static let magic: [UInt8] = Array("SBZH".utf8) + [1]

    private let data: Data
    private var keyStart: [UInt32] = []
    private var rowStart: [UInt32] = []
    private var completionStart: [String: Int] = [:]
    var isEmpty: Bool { keyStart.isEmpty }

    /// 先找 .bin，没有才读 .json。文件损坏时抛错，由调用方决定停用哪项功能。
    static func load(_ name: String, from directory: URL) throws -> ChineseTable {
        let packed = directory.appendingPathComponent(name + ".bin")
        if FileManager.default.fileExists(atPath: packed.path) {
            return try ChineseTable(packed: Data(contentsOf: packed, options: .mappedIfSafe))
        }
        return try ChineseTable(packed: pack(json: directory.appendingPathComponent(name + ".json")))
    }

    /// 核对 CRC，再走一遍全部内容并记下位置。通过后查询不会越界。
    init(packed data: Data) throws {
        guard data.starts(with: Self.magic) else { throw PackedFailure.corrupt }
        self.data = data
        try data.withUnsafeBytes { raw in
            var r = PackReader(p: try PackedChecksum.validate(raw, headerSize: Self.magic.count), i: Self.magic.count)
            let n = try r.int()
            // 每行至少占两个字节，位置用 UInt32 记。
            guard n <= (r.p.count - r.i) / 2, r.p.count <= UInt32.max else { throw PackedFailure.corrupt }
            keyStart.reserveCapacity(n)
            rowStart.reserveCapacity(n)
            for _ in 0..<n {
                keyStart.append(UInt32(r.i))
                _ = try r.bytes(r.int())
            }
            var sizes: [Int] = []
            sizes.reserveCapacity(n)
            for _ in 0..<n {
                rowStart.append(UInt32(r.i))
                let size = try r.int()
                sizes.append(size)
                for _ in 0..<size {
                    guard try !r.bytes(r.int()).isEmpty else { throw PackedFailure.corrupt }
                    _ = try r.int()
                }
            }
            for _ in 0..<(try r.int()) {
                let key = try r.string(r.int())
                completionStart[key] = r.i
                for _ in 0..<(try r.int()) {
                    let row = try r.int(), item = try r.int()
                    guard row < n, item < sizes[row] else { throw PackedFailure.corrupt }
                }
            }
            guard r.atEnd else { throw PackedFailure.corrupt }
        }
    }

    /// 查询用的读取位置。内容在 init 里已经逐条核对过。
    private struct Cursor {
        let p: UnsafePointer<UInt8>
        var i: Int
        mutating func int() -> Int {
            var n = 0, shift = 0
            while true {
                let b = p[i]
                i += 1
                n |= Int(b & 0x7f) << shift
                if b < 0x80 { return n }
                shift += 7
            }
        }
        mutating func bytes() -> UnsafeBufferPointer<UInt8> {
            let n = int()
            defer { i += n }
            return UnsafeBufferPointer(start: p + i, count: n)
        }
        mutating func skipEntries(_ n: Int) { for _ in 0..<n { _ = bytes(); _ = int() } }
        mutating func entry() -> ChineseCount {
            let word = String(decoding: bytes(), as: UTF8.self)
            return ChineseCount(word: word, count: int())
        }
    }

    private func read<T>(at start: Int, _ body: (inout Cursor) -> T) -> T {
        data.withUnsafeBytes {
            var c = Cursor(p: $0.bindMemory(to: UInt8.self).baseAddress!, i: start)
            return body(&c)
        }
    }

    private func row(_ key: String) -> Int? { key.nfcUTF8.withUnsafeBufferPointer(search) }

    private func search(_ key: UnsafeBufferPointer<UInt8>) -> Int? {
        read(at: 0) { c in
            var low = 0, high = keyStart.count
            while low < high {
                let mid = (low + high) / 2
                c.i = Int(keyStart[mid])
                let k = c.bytes()
                let shared = min(k.count, key.count)
                var order = shared == 0 ? 0 : Int(memcmp(k.baseAddress!, key.baseAddress!, shared))
                if order == 0 { order = k.count - key.count }
                if order == 0 { return mid }
                if order < 0 { low = mid + 1 } else { high = mid }
            }
            return nil
        }
    }

    func contains(_ key: String) -> Bool { row(key) != nil }

    /// 没有这个键时返回 nil。limit 是最多取几个词。
    func entries(_ key: String, limit: Int = .max) -> [ChineseCount]? {
        guard let row = row(key) else { return nil }
        return read(at: Int(rowStart[row])) { c in
            let n = min(c.int(), limit)
            return (0..<n).map { _ in c.entry() }
        }
    }

    func completions(_ key: String) -> [ChineseCount]? {
        guard let start = completionStart[key] else { return nil }
        return read(at: start) { c in
            (0..<c.int()).map { _ in
                let row = c.int(), item = c.int()
                var word = Cursor(p: c.p, i: Int(rowStart[row]))
                _ = word.int()
                word.skipEntries(item)
                return word.entry()
            }
        }
    }

    // MARK: - 打包

    static func rows(json: URL) throws -> ChineseRows {
        try JSONDecoder().decode(ChineseRows.self, from: Data(contentsOf: json))
    }

    static func pack(json: URL) throws -> Data {
        let rows = try rows(json: json)
        return try pack(rows, completions: isRime(json) ? shortForms(rows) : [:])
    }

    private static func isRime(_ json: URL) -> Bool { json.lastPathComponent == "rime.json" }

    /// 和 JSON 逐条比对：每个键的词和次数、每条补全。返回不同的条数。
    func mismatch(json: URL) throws -> Int {
        let rows = try Self.rows(json: json)
        let short = Self.isRime(json) ? Self.shortForms(rows) : [:]
        return abs(rows.count - keyStart.count) + rows.filter { entries($0.key) != $0.value }.count
            + abs(short.count - completionStart.count) + short.filter { completions($0.key) != $0.value }.count
    }

    static func pack(_ table: ChineseRows, completions: ChineseRows = [:]) throws -> Data {
        let sorted = table.map { (key: Array($0.key.utf8), entries: $0.value) }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
        var w = PackWriter(magic: magic)
        w.int(sorted.count)
        for row in sorted { try w.nfc(String(decoding: row.key, as: UTF8.self)) }
        var place: [String: [(count: Int, row: Int, item: Int)]] = [:]
        for (i, row) in sorted.enumerated() {
            w.int(row.entries.count)
            for (j, entry) in row.entries.enumerated() {
                try w.nfc(entry.word)
                w.int(entry.count)
                if !completions.isEmpty { place[entry.word, default: []].append((entry.count, i, j)) }
            }
        }
        w.int(completions.count)
        for key in completions.keys.sorted() {
            try w.nfc(key)
            w.int(completions[key]!.count)
            for entry in completions[key]! {
                guard let p = place[entry.word]?.first(where: { $0.count == entry.count }) else { throw PackedFailure.badLine(entry.word) }
                w.int(p.row)
                w.int(p.item)
            }
        }
        PackedChecksum.append(to: &w.data)
        return w.data
    }

    /// 只给末尾未拼完的音节和双字简拼补全。完整拼音仍走原词表。
    static func shortForms(_ dictionary: ChineseRows) -> ChineseRows {
        var completions: ChineseRows = [:]
        var syllables = Set<String>()
        for (py, entries) in dictionary {
            let single = entries.filter { $0.word.count == 1 }
            guard !single.isEmpty else { continue }
            syllables.insert(py)
            for length in 1..<py.count {
                completions[String(py.prefix(length)), default: []] += single.prefix(8)
            }
        }
        // 从词的实际读音分音节，不把所有声母的候选逐一做笛卡尔积。
        for (py, entries) in dictionary where py.count >= 3 {
            guard entries.contains(where: { $0.word.count == 2 }) else { continue }
            for split in 1...min(6, py.count - 1) {
                let a = String(py.prefix(split)), b = String(py.dropFirst(split))
                guard syllables.contains(a), syllables.contains(b),
                      let left = dictionary[a], let right = dictionary[b] else { continue }
                let key = String(a.prefix(1)) + String(b.prefix(1))
                for entry in entries where entry.word.count == 2 {
                    if left.contains(where: { $0.word == entry.word.prefix(1) }) &&
                       right.contains(where: { $0.word == entry.word.suffix(1) }) {
                        completions[key, default: []].append(entry)
                    }
                }
            }
        }
        for key in completions.keys {
            var seen = Set<String>()
            let sorted = completions[key]!.sorted { a, b in
                a.count == b.count ? a.word < b.word : a.count > b.count
            }
            completions[key] = Array(sorted.filter { seen.insert($0.word).inserted }.prefix(24))
        }
        return completions
    }
}
