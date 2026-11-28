import Foundation

/// 本机词频。输入线程更新计数，解码只读单笔开始时取到的快照。
public final class UserLexicon: @unchecked Sendable {
    private static let maxCount = 8
    private static let maxWords = 512
    static let maxLength = 48
    private static let maxFileBytes = 96 * 1024

    private struct Contents: Codable {
        var version = 1
        var english: [String: Int] = [:]
        var pinyin: [String: Int] = [:]
    }

    private let lock = NSLock()
    private let fileLock = NSLock()
    private var contents = Contents()

    public init() {}

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeBoard/learning/words.json")
    }

    /// 一次提交里同一个单元只加一次。
    public func learn(_ units: [String], in kind: Language.Kind) {
        update(units, in: kind, by: 1)
    }

    /// 刚提交又删掉的词减一次，减到零就移出。
    public func reject(_ units: [String], in kind: Language.Kind) {
        update(units, in: kind, by: -1)
    }

    public func forget(_ word: String, in kind: Language.Kind) {
        lock.withLock {
            let key = word.lowercased()
            if kind == .english { contents.english[key] = nil } else { contents.pinyin[key] = nil }
        }
    }

    public func clear() {
        lock.withLock { contents = Contents() }
    }

    /// 文件不存在时载入空词库。格式无效时抛错，保留当前词库。
    public func load(from url: URL) throws {
        try fileLock.withLock {
            let stored: Contents
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: Self.maxFileBytes + 1) ?? Data()
                guard data.count <= Self.maxFileBytes else { throw CocoaError(.fileReadCorruptFile) }
                stored = try JSONDecoder().decode(Contents.self, from: data)
                guard stored.version == 1, [stored.english, stored.pinyin].allSatisfy({ counts in
                    counts.count <= Self.maxWords && counts.allSatisfy {
                        Self.isUnit($0.key) && (1...Self.maxCount).contains($0.value)
                    }
                }) else { throw CocoaError(.fileReadCorruptFile) }
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                lock.withLock { contents = Contents() }
                return
            }
            lock.withLock { contents = stored }
        }
    }

    /// 在后台队列串行调度保存。每次写完整快照，原子替换旧文件。
    public func save(to url: URL) throws {
        try fileLock.withLock {
            let snapshot = lock.withLock { contents }
            let folder = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try encoder.encode(snapshot).write(to: url, options: .atomic)
        }
    }

    /// 学到的词（英文）或拼音单元的个数（设置窗口显示用）。
    public var learnedCount: Int { lock.withLock { contents.english.count + contents.pinyin.count } }

    func counts(in kind: Language.Kind) -> [String: Int] {
        lock.withLock { kind == .english ? contents.english : contents.pinyin }
    }

    static func isUnit(_ word: String) -> Bool {
        let bytes = word.utf8
        return (1...maxLength).contains(bytes.count) && bytes.allSatisfy { (97...122).contains($0) }
    }

    private func update(_ units: [String], in kind: Language.Kind, by delta: Int) {
        let words = Set(units.map { $0.lowercased() }.filter(Self.isUnit))
        guard !words.isEmpty else { return }
        lock.withLock {
            if kind == .english {
                Self.update(words, by: delta, counts: &contents.english)
            } else {
                Self.update(words, by: delta, counts: &contents.pinyin)
            }
        }
    }

    private static func update(_ words: Set<String>, by delta: Int, counts: inout [String: Int]) {
        for word in words.sorted() {
            let next = min(maxCount, counts[word, default: 0] + delta)
            if next <= 0 {
                counts[word] = nil
            } else {
                if counts[word] == nil, counts.count == maxWords,
                   let least = counts.min(by: { ($0.value, $0.key) < ($1.value, $1.key) }) {
                    counts[least.key] = nil
                }
                counts[word] = next
            }
        }
    }
}
