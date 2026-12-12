import Foundation

/// 本机词频。输入线程更新计数，解码只读单笔开始时取到的快照。
public final class UserLexicon: @unchecked Sendable {
    private static let maxCount = 8
    private static let maxWords = 512
    private static let maxPairs = 512
    static let maxLength = 48
    private static let maxFileBytes = 160 * 1024

    private struct Pair: Codable, Hashable {
        let previous: String
        let next: String
    }

    private struct StoredPair: Codable, Equatable {
        let words: Pair
        let count: Int
    }

    private struct Contents: Codable, Equatable {
        var version = 2
        var english: [String: Int] = [:]
        var pinyin: [String: Int] = [:]
        var englishPairs: [StoredPair]? = []
    }

    private let lock = NSLock()
    private let fileLock = NSLock()
    private var saved: (url: URL, contents: Contents, needsBackup: Bool)?
    private var contents = Contents()
    private var pairCounts: [String: [String: Int]] = [:]
    private var pairOrder: [Pair] = []   // 最早确认的在前面
    private var _revision: UInt64 = 1

    public init() {}

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeBoard/learning/words.json")
    }

    /// 探针和测试平台只在显式指定临时词库时读写文件。
    public static func persistenceURL(arguments: [String], overridePath: String?,
                                      defaultPath: @autoclosure () -> URL = UserLexicon.defaultURL) -> URL? {
        if let overridePath { return URL(fileURLWithPath: overridePath) }
        if arguments.dropFirst().contains(where: {
            $0.hasPrefix("--probe-") || $0.hasPrefix("--bench-") || $0 == "--test-bench"
        }) { return nil }
        return defaultPath()
    }

    /// 一次提交里同一个单元只加一次。
    public func learn(_ units: [String], in kind: Language.Kind) {
        update(units, in: kind, after: nil, includingPairs: false, by: 1)
    }

    /// 同时学习相邻的英文词对。传入原始单元，避免越过不符合规则的词。
    public func learn(_ units: [String], in kind: Language.Kind, after previous: String?) {
        update(units, in: kind, after: previous, includingPairs: true, by: 1)
    }

    /// 刚提交又删掉的词减一次，减到零就移出。
    public func reject(_ units: [String], in kind: Language.Kind) {
        update(units, in: kind, after: nil, includingPairs: false, by: -1)
    }

    public func reject(_ units: [String], in kind: Language.Kind, after previous: String?) {
        update(units, in: kind, after: previous, includingPairs: true, by: -1)
    }

    public func forget(_ word: String, in kind: Language.Kind) {
        lock.withLock {
            _revision &+= 1
            let key = word.lowercased()
            if kind == .english {
                contents.english[key] = nil
                for pair in pairOrder.filter({ $0.previous == key || $0.next == key }) {
                    removePair(pair)
                }
            } else {
                contents.pinyin[key] = nil
            }
        }
    }

    public func clear() {
        lock.withLock {
            _revision &+= 1
            contents = Contents()
            pairCounts = [:]
            pairOrder = []
        }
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
                guard (stored.version == 1 || stored.version == 2 && stored.englishPairs != nil),
                      [stored.english, stored.pinyin].allSatisfy({ counts in
                    counts.count <= Self.maxWords && counts.allSatisfy {
                        Self.isUnit($0.key) && (1...Self.maxCount).contains($0.value)
                    }
                }) else { throw CocoaError(.fileReadCorruptFile) }
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                clear()
                saved = (url, Contents(), false)
                return
            }
            let pairs = stored.version == 2 ? stored.englishPairs ?? [] : []
            guard pairs.count <= Self.maxPairs else { throw CocoaError(.fileReadCorruptFile) }
            var loadedPairs: [String: [String: Int]] = [:]
            for pair in pairs {
                let (previous, next) = (pair.words.previous, pair.words.next)
                guard Self.isUnit(previous), Self.isUnit(next), (1...Self.maxCount).contains(pair.count),
                      loadedPairs[previous]?[next] == nil else { throw CocoaError(.fileReadCorruptFile) }
                loadedPairs[previous, default: [:]][next] = pair.count
            }
            lock.withLock {
                _revision &+= 1
                contents = Contents(english: stored.english, pinyin: stored.pinyin)
                pairCounts = loadedPairs
                pairOrder = pairs.map(\.words)
            }
            saved = (url, Contents(english: stored.english, pinyin: stored.pinyin, englishPairs: pairs),
                     stored.version == 1)
        }
    }

    /// 词库变动后才写完整快照，原子替换旧文件。
    public func save(to url: URL) throws {
        try fileLock.withLock {
            let snapshot = lock.withLock {
                var snapshot = contents
                snapshot.englishPairs = pairOrder.compactMap { words in
                    pairCounts[words.previous]?[words.next].map { StoredPair(words: words, count: $0) }
                }
                return snapshot
            }
            let previous = saved.flatMap { $0.url == url ? $0 : nil }
            guard snapshot != (previous?.contents ?? Contents()) else { return }
            let folder = url.deletingLastPathComponent()
            let files = FileManager.default
            if !files.fileExists(atPath: folder.path) {
                try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let data = try encoder.encode(snapshot)
            if previous?.needsBackup == true {
                let backup = url.deletingPathExtension().appendingPathExtension("v1.json")
                do {
                    try files.copyItem(at: url.resolvingSymlinksInPath(), to: backup)
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // 第一次迁移留下的备份已经存在。
                }
            }
            try data.write(to: url, options: .atomic)
            saved = (url, snapshot, false)
        }
    }

    /// 学到的词（英文）或拼音单元的个数（设置窗口显示用）。
    public var learnedCount: Int { lock.withLock { contents.english.count + contents.pinyin.count } }

    package func snapshot(in kind: Language.Kind) -> (words: [String: Int], pairs: [String: [String: Int]]) {
        lock.withLock { kind == .english ? (contents.english, pairCounts) : (contents.pinyin, [:]) }
    }

    package func versionedSnapshot(in kind: Language.Kind) -> (revision: UInt64, words: [String: Int], pairs: [String: [String: Int]]) {
        lock.withLock { (_revision, kind == .english ? contents.english : contents.pinyin, kind == .english ? pairCounts : [:]) }
    }

    package var revision: UInt64 { lock.withLock { _revision } }

    package func followers(after word: String) -> [String: Int] {
        lock.withLock { pairCounts[word] ?? [:] }
    }

    static func isUnit(_ word: String) -> Bool {
        let bytes = word.utf8
        return (1...maxLength).contains(bytes.count) && bytes.allSatisfy { (97...122).contains($0) }
    }

    private func update(_ units: [String], in kind: Language.Kind, after previous: String?,
                        includingPairs: Bool, by delta: Int) {
        let normalized = units.map { $0.lowercased() }
        let words = Set(normalized.filter(Self.isUnit))
        guard !words.isEmpty else { return }
        lock.withLock {
            _revision &+= 1
            if kind == .english {
                Self.update(words, by: delta, counts: &contents.english)
                if includingPairs {
                    let chain = (previous.map { [$0.lowercased()] } ?? []) + normalized
                    var seen = Set<Pair>()
                    for (a, b) in zip(chain, chain.dropFirst()) where Self.isUnit(a) && Self.isUnit(b) {
                        let pair = Pair(previous: a, next: b)
                        if seen.insert(pair).inserted { updatePair(pair, by: delta) }
                    }
                }
            } else {
                Self.update(words, by: delta, counts: &contents.pinyin)
            }
        }
    }

    private func updatePair(_ pair: Pair, by delta: Int) {
        let old = pairCounts[pair.previous]?[pair.next] ?? 0
        let count = min(Self.maxCount, old + delta)
        if count <= 0 {
            if old > 0 { removePair(pair) }
        } else {
            if delta > 0 {
                if old > 0 { pairOrder.removeAll { $0 == pair } }
                if pairOrder.count == Self.maxPairs { removePair(pairOrder[0]) }
                pairOrder.append(pair)
            }
            pairCounts[pair.previous, default: [:]][pair.next] = count
        }
    }

    private func removePair(_ pair: Pair) {
        pairOrder.removeAll { $0 == pair }
        pairCounts[pair.previous]?[pair.next] = nil
        if pairCounts[pair.previous]?.isEmpty == true { pairCounts[pair.previous] = nil }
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
