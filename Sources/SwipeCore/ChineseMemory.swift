import Foundation

/// 记住常打的整句。再次从头打到某一段时，把剩下的部分作为一个候选。
/// 只在主线程用。只出现一次的句子留在内存里，第二次才写进文件。
package final class ChineseMemory {
    package struct Phrase: Codable, Equatable {
        package var words: [String]
        package var count: Int
        /// 越大越近。只用来排先后，不记具体时间。
        var order: Int
        package var text: String { words.joined() }
    }
    private struct Contents: Codable {
        var version = 1
        var enabled = true
        var phrases: [Phrase] = []
    }

    static let maxLength = 20, maxPhrases = 300, maxCount = 99, maxBytes = 256 * 1024
    /// 一次最多补几个字，太长的先补前面几个词。
    static let maxRest = 8

    package private(set) var phrases: [String: Phrase] = [:]
    package var enabled = true
    /// 测试平台打题时不记。
    package var paused: () -> Bool = { false }
    private var clock = 0
    /// 见过几次才放到第一位。次数不够的放第二位。
    package var firstAfter = 2
    /// false：只补下一个词，不补剩下的整段（对照实验用）。
    package var wholeRest = true
    /// 最多插几个。
    package var slots = 2

    package init() {}

    private static func valid(_ text: String) -> Bool {
        (3...maxLength).contains(text.count) && text.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) }
    }

    package func learn(_ words: [String]) {
        let text = words.joined()
        // 整句连划后一次选完只算一段，也要记。单段太短的多半只是一个词。
        guard enabled, words.count > 1 || text.count >= 4 else { return }
        guard Self.valid(text) else { return }
        clock += 1
        var p = phrases[text] ?? Phrase(words: words, count: 0, order: 0)
        // 一次点出的整段不该把以前分好的词并掉。
        if words.count > p.words.count { p.words = words }
        p.count = min(Self.maxCount, p.count + 1)
        p.order = clock
        phrases[text] = p
        if phrases.count > Self.maxPhrases, let old = phrases.values.min(by: { ($0.count, $0.order) < ($1.count, $1.order) }) {
            phrases[old.text] = nil
        }
    }

    package func forget(_ text: String) { phrases[text] = nil }
    package func clear() { phrases = [:]; clock = 0 }

    /// 常用的在前，最多 limit 句。
    package func top(_ limit: Int) -> [Phrase] {
        Array(phrases.values.sorted { ($0.count, $0.order) > ($1.count, $1.order) }.prefix(limit))
    }

    /// 前文必须和记住的句子从头对上，所以“今天天气”的习惯不会带到“北京天气”。
    package func merge(_ context: String, into list: [String]) -> [String] {
        guard enabled, !context.isEmpty else { return list }
        var found: [String: (sum: Int, order: Int)] = [:]
        for p in phrases.values where p.text.count > context.count && p.text.hasPrefix(context) {
            var rest = String(p.text.dropFirst(context.count)), at = 0
            if !wholeRest || rest.count > Self.maxRest {
                // 按词的边界截短。前文停在某个词中间时，先补完那个词。
                var cut = ""
                for w in p.words {
                    at += w.count
                    guard at > context.count else { continue }
                    let piece = String(p.text.prefix(at).dropFirst(context.count))
                    if !cut.isEmpty && (!wholeRest || piece.count > Self.maxRest) { break }
                    cut = piece
                }
                rest = cut
            }
            let old = found[rest] ?? (0, 0)
            found[rest] = (old.sum + p.count, max(old.order, p.order))
        }
        guard !found.isEmpty else { return list }
        let picks = found.sorted { ($0.value.sum, $0.value.order) > ($1.value.sum, $1.value.order) }.prefix(slots)
        var out = list.filter { found[$0] == nil || !picks.map(\.key).contains($0) }
        for (i, p) in picks.enumerated() {
            let place = i == 0 && p.value.sum >= firstAfter ? 0 : i + 1
            out.insert(p.key, at: min(place, out.count))
        }
        return Array(out.prefix(24))
    }

    // MARK: - 文件

    package func load(from url: URL) throws {
        let data: Data
        do { data = try Data(contentsOf: url) } catch let e as CocoaError where e.code == .fileReadNoSuchFile { return }
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileReadCorruptFile) }
        let c = try JSONDecoder().decode(Contents.self, from: data)
        guard c.version == 1, c.phrases.count <= Self.maxPhrases,
              c.phrases.allSatisfy({ Self.valid($0.text) && (2...Self.maxCount).contains($0.count) && (0..<Int.max / 2).contains($0.order) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        enabled = c.enabled
        phrases = Dictionary(c.phrases.map { ($0.text, $0) }, uniquingKeysWith: { a, _ in a })
        clock = c.phrases.map(\.order).max() ?? 0
    }

    /// 只写出现过两次以上的句子，文件只有本用户能读。
    package func save(to url: URL) throws {
        let kept = phrases.values.filter { $0.count > 1 }.sorted { $0.order < $1.order }
        let files = FileManager.default
        if kept.isEmpty, enabled {
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            return
        }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Contents(enabled: enabled, phrases: kept)).write(to: url, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
