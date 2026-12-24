import Foundation
import SwipeCore

func checkPackedData(_ only: String? = nil) {
    // 词 a、b、ab：前缀树 4 个节点；二元组 a b、a ab。
    let decoder = PathDecoder(entries: [("a", 4, "甲"), ("b", 2, nil), ("ab", 1, "乙")], joiner: " ")
    decoder.setBigrams([("a", "b", 2), ("a", "ab", 1)])
    let lexicon = decoder.lexiconImage.data, bigrams = decoder.bigramImage!.data
    func load(_ kind: FlatImage.Kind, _ data: Data) throws {
        let image = try FlatImage(data as NSData, kind: kind)
        if kind == .lexicon { _ = try PathDecoder(image: image, joiner: " ") } else { try decoder.setBigrams(image: image) }
    }
    var exercised = false
    func rejects(_ name: String, _ kind: FlatImage.Kind, _ data: Data) {
        guard only == nil || only == name else { return }
        exercised = true
        do {
            try load(kind, data)
            check(false, "打包格式应拒绝 \(name)")
        } catch is PackedFailure {
            check(true, "打包格式拒绝 \(name)")
        } catch {
            check(false, "打包格式拒绝 \(name)，但返回了意外错误 \(error)")
        }
    }
    /// 改第 section 个数组的第 index 个 32 位数，再补上正确的 CRC：只能靠核对内容发现。
    func patch(_ data: Data, _ section: Int, _ index: Int, _ value: Int32) -> Data {
        var d = data
        let at = Int(d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24 + section * 8, as: UInt32.self) }) + index * 4
        withUnsafeBytes(of: value.littleEndian) { d.replaceSubrange(at..<(at + 4), with: $0) }
        return resealed(d)
    }
    if only == nil {
        let intact = (try? load(.lexicon, patch(lexicon, 0, 0, 0b11))) != nil && (try? load(.bigrams, patch(bigrams, 1, 0, 1))) != nil
        check(intact, "打包格式接受完好的数据（改写成原值、重算 CRC）")
    }
    rejects("truncated", .lexicon, Data(lexicon.dropLast()))
    rejects("bad-header", .lexicon, Data([0]) + lexicon.dropFirst())
    rejects("wrong-kind", .bigrams, lexicon)
    rejects("mask-letter", .lexicon, patch(lexicon, 0, 0, 0b11 | 1 << 26))
    rejects("child-base", .lexicon, patch(lexicon, 1, 1, 9))
    rejects("child-range", .lexicon, patch(lexicon, 2, 0, 4))
    rejects("child-root", .lexicon, patch(lexicon, 2, 0, 0))
    rejects("unit-range", .lexicon, patch(lexicon, 3, 1, 3))
    rejects("text-offset", .lexicon, patch(lexicon, 7, 1, 99))
    rejects("text-end", .lexicon, patch(lexicon, 7, 3, 3))
    rejects("hint-offset", .lexicon, patch(lexicon, 9, 1, -1))
    rejects("section-range", .lexicon, { var d = lexicon; d[28 + 6 * 8 + 1] = 0xff; return resealed(d) }())
    rejects("bigram-offset", .bigrams, patch(bigrams, 0, 1, 3))
    rejects("bigram-target", .bigrams, patch(bigrams, 1, 1, 3))
    rejects("follower-target", .bigrams, patch(bigrams, 4, 0, -1))
    let other = PathDecoder(entries: [("a", 4, "甲"), ("b", 3, nil), ("ab", 1, "乙")], joiner: " ")
    other.setBigrams([("a", "b", 2)])
    rejects("other-lexicon", .bigrams, other.bigramImage!.data)
    if !exercised { check(false, "没有这一项打包格式检查") }
}

private func resealed(_ data: Data) -> Data {
    var d = data
    let crc = d.withUnsafeBytes { PackedChecksum.checksum(UnsafeRawBufferPointer(rebasing: $0[12...])) }
    withUnsafeBytes(of: crc.littleEndian) { d.replaceSubrange(8..<12, with: $0) }
    return d
}

func checkPersonalFocus() throws {
    let url = try temporaryFixture("personal-focus", #"{"version":1,"english":{"helo":8},"pinyin":{}}"#)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let decoder = PathDecoder(entries: [("hello", 100, nil), ("help", 50, nil), ("hero", 10, nil)], joiner: " ")
    decoder.params.freqWeight = 0
    let path = idealPath("helo")
    for state: Bool? in [true, nil] {
        let sink = RecordingSink()
        let c = InputController(sink: sink, recognizer: decoder)
        try c.loadLearnedWords(from: url)
        var secure: Bool? = false
        c.wordLearningIsSecure = { secure }
        let corpus = decoder.recognize(path, limit: 3).map(\.text)
        let preview = c.previewWork(path)()
        var previewText: String?
        let deliverPreview = c.guardLivePreview { previewText = $0?.text }
        var jobs: [(work: () -> [SwipeCandidate], done: ([SwipeCandidate]) -> Void)] = []
        c.runRecognition = { work, done in jobs.append((work, done)) }
        func finish() {
            let job = jobs.removeFirst()
            job.done(job.work())
        }
        var committed: [String] = []
        c.onEvent = { event in
            if case let .stroke(_, _, _, info, _) = event { committed.append(contentsOf: info.map(\.text)) }
        }
        c.swipe(path)
        let job = jobs.removeFirst()
        let old = job.work()
        secure = state
        c.invalidateWordLearningContext()
        deliverPreview(preview)
        job.done(old)
        let focus = String(describing: state)
        check(preview?.text == "helo" && old.first?.text == "helo" && !corpus.isEmpty && !corpus.contains("helo"),
              "焦点 \(focus) 检查确实解出了词表外个人词 helo，语料候选为 \(corpus)")
        check(previewText == nil, "焦点 \(focus) 拒绝迟到的个人预览，实得 \(previewText ?? "-")")
        check(sink.text.isEmpty && c.candidates.isEmpty && committed.isEmpty && c.isRecognizing,
              "焦点 \(focus) 迟到结果回主线程时先不出字，原笔画继续识别，实得 \(sink.text) \(c.candidates)")
        while !jobs.isEmpty { finish() }
        check(c.candidates == corpus && sink.text == corpus.first && committed == corpus && !c.isRecognizing,
              "焦点 \(focus) 原笔画改用语料结果，实得 \(sink.text) \(c.candidates)")
        c.breakContext()
        secure = false
        // 用另一条笔画让 helo 出现在候选栏而不是首选，模拟点下前安全输入状态已变。
        let pickPath = idealPath("help")
        c.swipe(pickPath)
        finish()
        let alternate: Int? = c.candidates.firstIndex(of: "helo").flatMap { $0 == 0 ? nil : $0 }
        check(c.candidates.contains("helo") && alternate != nil,
              "焦点 \(focus) 点选前确实显示了个人候选，实得 \(c.candidates)")
        secure = state
        let beforePick = sink.text
        if let alternate { c.pickCandidate(alternate) }
        check(sink.text == beforePick && c.candidates.isEmpty, "焦点 \(focus) 拒绝旧个人候选点选")
        secure = false
        c.swipe(pickPath)
        finish()
        secure = state
        c.invalidateWordLearningContext()
        check(c.candidates.isEmpty, "焦点 \(focus) 重新判定时撤下已显示的个人候选")
    }
}

func checkLexiconMigration() throws {
    let legacy = #"{"version":1,"english":{"helo":2},"pinyin":{"ni":1}}"#
    let url = try temporaryFixture("words", legacy)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let original = Data(legacy.utf8)
    let backup = url.deletingLastPathComponent().appendingPathComponent("words.v1.json")
    let model = UserLexicon()
    let probeURL = UserLexicon.persistenceURL(arguments: ["SwipeBoard", "--probe-frames"],
                                              overridePath: nil, defaultPath: url)
    if let probeURL {
        try model.load(from: probeURL)
        try model.save(to: probeURL)
    }
    check(probeURL == nil, "探针不打开默认个人词库")
    check(UserLexicon.persistenceURL(arguments: ["SwipeBoard", "--bench-selftest"],
                                    overridePath: nil, defaultPath: url) == nil, "测试平台不打开默认个人词库")
    check(UserLexicon.persistenceURL(arguments: ["SwipeBoard", "--probe-daily"],
                                    overridePath: url.path, defaultPath: url) == url, "探针允许显式指定个人词库")
    let afterProbe = try Data(contentsOf: url)
    check(afterProbe == original, "探针保留默认 v1 文件的原始字节")
    if probeURL != nil { try original.write(to: url) }

    try model.load(from: url)
    model.forget("absent", in: .english)
    try model.save(to: url)
    let cleanSave = try Data(contentsOf: url)
    check(cleanSave == original && !FileManager.default.fileExists(atPath: backup.path), "未改动的 v1 不迁移也不备份")
    try original.write(to: url)
    try model.load(from: url)
    model.learn(["world"], in: .english)
    try model.save(to: url)
    let backupData = try? Data(contentsOf: backup)
    let migrated = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    check(backupData == original && migrated?["version"] as? Int == 2
          && migrated?["english"] as? [String: Int] == ["helo": 2, "world": 1]
          && migrated?["pinyin"] as? [String: Int] == ["ni": 1], "首次迁移写入 v2，并保留原 v1 字节")
    let priorBackup = Data("previous backup".utf8)
    try priorBackup.write(to: backup)
    try original.write(to: url)
    try model.load(from: url)
    model.learn(["other"], in: .english)
    try model.save(to: url)
    let retained = try Data(contentsOf: backup)
    let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    check(retained == priorBackup && (updated?["english"] as? [String: Int])?["other"] == 1,
          "已有备份时保留备份，仍写入新词库")
}

func checkTypedSymbol() throws {
    let url = try temporaryFixture("typed-symbol", "")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let decoder = PathDecoder(entries: [("alpha", 5, nil)], joiner: " ")
    let c = InputController(sink: RecordingSink(), recognizer: decoder)
    c.wordLearningIsSecure = { false }
    for ch in "alpha+b alpha " {
        c.tap(ch == " " ? special(.space) : key(ch, ch == "+" ? .symbols : .letters))
    }
    try c.saveLearnedWords(to: url)
    let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    let words = stored?["english"] as? [String: Int]
    let pairs = stored?["englishPairs"] as? [[String: Any]]
    check(words == ["b": 1, "alpha": 1] && pairs?.count == 1
          && pairs?.first?["words"] as? [String: String] == ["previous": "b", "next": "alpha"],
          "符号前的字母丢弃，符号后的字母单独学习，实得 \(String(describing: words)) \(String(describing: pairs))")
}

func checkResourceFallback() throws {
    let bad = try temporaryFixture("fixture", "broken packed resource", extension: "bin")
    let folder = bad.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    func load() throws -> [(text: String, hint: String?, cost: Double)] {
        let d = try Lexicon.loadDecoder(named: "fixture", resourceDirectory: folder, sourceDirectory: source)
        return (0..<d.unitCount).map(d.unit(at:))
    }
    try Data("nihao\t10\t你好\n".utf8).write(to: source.appendingPathComponent("fixture.txt"))
    let fallback = try? load()
    check(fallback?.count == 1 && fallback?.first?.text == "nihao" && fallback?.first?.hint == "你好",
          "损坏的 bin 回退到文本词表，保留拼音提示")
    try Data("bundled\t10\n".utf8).write(to: folder.appendingPathComponent("fixture.txt"))
    check(try load().map(\.text) == ["bundled"], "包内 txt 优先于源码仓库的 txt")
    let rows: [(word: String, count: Double, hint: String?)] = [("ab", 5.99701e+06, nil), ("nihao", 174.415, "你好")]
    let valid = PathDecoder(entries: rows, joiner: "").lexiconImage.data
    try valid.write(to: bad)
    check(try load().map(\.text) == ["ab", "nihao"], "完好的包内 bin 优先于 txt")
    check(try lexiconMismatch(Lexicon.loadDecoder(named: "fixture", resourceDirectory: folder, sourceDirectory: source), rows) == 0,
          "完好的 bin 和文本逐条一致")

    func fallsBack(_ data: Data) throws -> Bool {
        try data.write(to: bad)
        return try load().map(\.text) == ["bundled"]
    }
    var missed: [Int] = []
    for i in valid.indices {
        var mutated = valid
        mutated[i] ^= 0xff
        if try !fallsBack(mutated) { missed.append(i) }
    }
    check(missed.isEmpty, "逐个字节改坏 bin 都回退到包内 txt，漏过的字节位置：\(missed)")
    check(try fallsBack(Data(valid.dropLast())), "截断的 bin 回退到包内 txt")
    var oldVersion = valid
    oldVersion[4] = 2
    check(try fallsBack(oldVersion), "旧版 bin 回退到包内 txt")
    check(try fallsBack(PathDecoder(entries: [], joiner: "").lexiconImage.data), "没有词的 bin 回退到包内 txt")

    // 更新 App 时整包替换：正在用的映射跟着旧文件走，新内容、删除都不影响已加载的解码器。
    let words: [(String, Double, String?)] = (0..<4000).map { i in
        let letters: [UInt8] = [i / 676, i / 26 % 26, i % 26].map { UInt8(97 + $0) }
        return (String(decoding: letters, as: UTF8.self), 1, nil)
    }
    try PathDecoder(entries: words, joiner: "").lexiconImage.data.write(to: bad)
    let running = try Lexicon.loadDecoder(named: "fixture", resourceDirectory: folder, sourceDirectory: nil)
    let staged = folder.appendingPathComponent("staged.bin")
    try Data(repeating: 0, count: 100).write(to: staged)
    try FileManager.default.removeItem(at: bad)
    try FileManager.default.moveItem(at: staged, to: bad)
    check((0..<running.unitCount).allSatisfy { running.unit(at: $0).text == words[$0].0 }, "bin 被整个替换后，已加载的解码器照常可用")
}

func checkPackagedResources() throws {
    let bin = try temporaryFixture("words-en", "", extension: "bin")
    let folder = bin.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let en = PathDecoder(entries: [("ab", 10, nil), ("hello", 5, nil)], joiner: " ")
    en.setBigrams([("ab", "hello", 10)])
    let zh = PathDecoder(entries: [("nihao", 10, "你好")], joiner: "")
    for (name, valid) in [("words-en", en.lexiconImage.data), ("pinyin-zh", zh.lexiconImage.data), ("bigrams-en", en.bigramImage!.data)] {
        func readCount() throws -> Int {
            if name == "bigrams-en" {
                try Lexicon.installBigrams(named: name, into: en, resourceDirectory: folder, sourceDirectory: nil)
                return en.bigramCount
            }
            return try Lexicon.loadDecoder(named: name, resourceDirectory: folder, sourceDirectory: nil).unitCount
        }
        let file = folder.appendingPathComponent("\(name).bin")
        try valid.write(to: file)
        check(try readCount() == (name == "words-en" ? 2 : 1), "仅含 bin 时正常读取 \(name)")

        var badCRC = valid
        badCRC[badCRC.count - 1] ^= 0xff
        var oldVersion = valid
        oldVersion[4] = 2
        for (reason, bytes) in [("CRC 不匹配", badCRC), ("截断", Data(valid.prefix(valid.count / 2))),
                                ("空文件", Data()), ("旧版", oldVersion)] {
            try bytes.write(to: file)
            let label = "仅含 bin 时 \(name) \(reason) 报告资源损坏"
            do {
                _ = try readCount()
                check(false, "\(label)，实际读入了数据")
            } catch Lexicon.ResourceError.corrupt(let resource, PackedFailure.corrupt) {
                check(resource == name, label)
            } catch {
                check(false, "\(label)，实际错误：\(error)")
            }
        }
    }
    do {
        _ = try Lexicon.loadDecoder(named: "absent", resourceDirectory: folder, sourceDirectory: nil)
        check(false, "缺失的资源应报告缺失")
    } catch Lexicon.ResourceError.missing(let name) {
        check(name == "absent", "缺失的资源报告缺失")
    }
}

func checkLexiconStartupNotices() {
    let cases: [(Language.Kind, Lexicon.ResourceError, String, String)] = [
        (.english, .missing("words-en"), "找不到英文词表 words-en", "English word list words-en is missing"),
        (.english, .corrupt("words-en", PackedFailure.corrupt), "英文词表 words-en 损坏或无法读取",
         "English word list words-en is damaged or unreadable"),
        (.pinyin, .missing("pinyin-zh"), "中文不可用：找不到拼音词表", "Chinese Unavailable: Pinyin Word List Missing"),
        (.pinyin, .corrupt("pinyin-zh", PackedFailure.corrupt), "中文不可用：拼音词表损坏或无法读取",
         "Chinese Unavailable: Pinyin Word List Damaged or Unreadable"),
    ]
    for (language, error, zh, en) in cases {
        let notice = LexiconStartupNotice(language: language, error: error)
        check(notice.title == (zh, en) && notice.recovery == ("请重新下载 SwipeBoard。", "Please download SwipeBoard again."),
              "词表提示包含原因和重新下载的中英文说明：\(zh)")
    }
}

/// App 启动用的 Lexicon.installBigrams：映射包内 bin，坏了换包内文本，只有坏文件时报错且不动已装的二元组。
func checkInstallBigrams() throws {
    let bin = try temporaryFixture("bigrams-en", "", extension: "bin")
    let folder = bin.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    func decoder() -> PathDecoder {
        PathDecoder(entries: [("ab", 100, nil), ("hello", 50, nil), ("world", 40, nil)], joiner: " ")
    }
    let d = decoder()
    d.setBigrams([("ab", "hello", 10)])
    let valid = d.bigramImage!.data
    d.setBigrams([])
    check(d.nextWords(after: "ab").isEmpty, "清空二元组后没有推荐")
    try valid.write(to: bin)
    try Lexicon.installBigrams(named: "bigrams-en", into: d, resourceDirectory: folder, sourceDirectory: nil)
    check(d.nextWords(after: "ab") == ["hello"], "installBigrams 读包内 bin")

    var corrupt = valid
    corrupt[corrupt.count - 1] ^= 0xff
    try corrupt.write(to: bin)
    do {
        try Lexicon.installBigrams(named: "bigrams-en", into: d, resourceDirectory: folder, sourceDirectory: nil)
        check(false, "installBigrams 只有坏的 bin 时报告资源损坏，实际没报")
    } catch Lexicon.ResourceError.corrupt(let name, _) {
        check(name == "bigrams-en", "installBigrams 只有坏的 bin 时报告资源损坏")
    }
    check(d.nextWords(after: "ab") == ["hello"], "installBigrams 读坏 bin 失败后已装的二元组不变")

    try Data("ab world\t10\n".utf8).write(to: folder.appendingPathComponent("bigrams-en.txt"))
    let e = decoder()
    try Lexicon.installBigrams(named: "bigrams-en", into: e, resourceDirectory: folder, sourceDirectory: nil)
    check(e.nextWords(after: "ab") == ["world"], "installBigrams 的 bin 坏了回退到包内 txt")
}

private func temporaryFixture(_ name: String, _ text: String, extension ext: String = "json") throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name).appendingPathExtension(ext)
    try Data(text.utf8).write(to: url)
    return url
}

/// 打包时不合法的源文本要报错，不能照样打出一份“核对通过”的包，也不能动原来的文件。
func checkStrictPacking() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func rejects(_ file: String, _ text: String) throws -> Bool {
        let src = folder.appendingPathComponent(file)
        try Data(text.utf8).write(to: src)
        do { _ = try pack(src, to: folder.appendingPathComponent("out.bin")); return false } catch is PackedFailure { return true }
    }
    for (name, row) in [("nan", "world\tnan"), ("inf", "world\tinf"), ("负数", "world\t-1"), ("0", "world\t0"), ("十六进制", "world\t0x10"),
                        ("不是数", "world\toops"), ("多一列", "world\t4\thint\textra"), ("少一列", "world"),
                        ("指数下溢", "world\t1.1e\(Int.min)"), ("指数上溢", "world\t10e\(Int.max)")] {
        check(try rejects("words-en.txt", "hello\t5\n\(row)\n"), "打包词表拒绝次数或列数不对的行：\(name)")
    }
    check(try rejects("words-en.txt", "a\t1e308\nb\t1e308\n"), "打包词表拒绝总和溢出的次数")
    check(try !rejects("words-en.txt", "ab\t5.99701e+06\nhello\t174.415\n"), "打包词表接受正常的行")
    for (name, text) in [("重复的词对", "ab hello\t1\nab  hello\t2\n"), ("次数是 nan", "ab hello\tnan\n"), ("三个词", "ab hello ab\t1\n"), ("多一列", "ab hello\t1\tx\n")] {
        check(try rejects("bigrams-en.txt", text), "打包二元组拒绝：\(name)")
    }
    check(try !rejects("bigrams-en.txt", "ab hello\t1\nhello ab\t2\n"), "打包二元组接受正常的行")

    // 整条 --pack 命令：失败时原来的文件不变，也不留临时文件；成功时替换。
    let src = folder.appendingPathComponent("words-en.txt"), dst = folder.appendingPathComponent("words-en.bin")
    func run(_ text: String) throws -> Int32 {
        try Data(text.utf8).write(to: src)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--pack", src.path, dst.path]
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
    let original = Data("原来的文件".utf8)
    try original.write(to: dst)
    check(try run("hello\t5\nworld\toops\n") != 0 && Data(contentsOf: dst) == original, "--pack 失败时不动原来的文件")
    check(try run("hello\t5\nworld\t4\n") == 0 && Data(contentsOf: dst) != original, "--pack 成功时替换原来的文件")
    check(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".") }, "--pack 不留临时文件")
}

/// 独立中文的表：打包后和 JSON 一样，缺哪份、坏哪份就只停用对应的功能。
func checkPackedChinese() throws {
    let source = Lexicon.sourceDirectory.appendingPathComponent("Chinese")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var packed: [String: Data] = [:]
    for name in PackedChinese.names {
        let json = source.appendingPathComponent("\(name).json")
        let data = try PackedChinese.pack(json: json)
        check(try PackedChinese.mismatch(data, json: json) == 0, "中文表 \(name) 打包后和 JSON 一样")
        packed[name] = data
        try data.write(to: folder.appendingPathComponent("\(name).bin"))
    }
    let context = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("context.json"))) as? [String: [[Any]]]
    check(context?.isEmpty == false && context!.values.allSatisfy { row in
        guard row.count > 1, row[0][0] as? String == "*", let total = row[0][1] as? Int else { return false }
        let counts = row.dropFirst().compactMap { $0[1] as? Int }
        return counts.count == row.count - 1 && counts.allSatisfy { $0 > 0 } && counts.reduce(0, +) <= total
    }, "搭配表每行先是总次数，不小于各项之和")
    let words = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("words.json"))) as? [String: [Any]]
    check(words?.isEmpty == false && words!.values.allSatisfy(\.isEmpty), "边界词表只有词")
    // 可选的本地统计：借 t2ranking 的内容代替，不依赖仓库外的文件。
    packed["qbqtc"] = packed["t2ranking"]
    func works() -> (direct: Bool, system: Bool, qq: Bool, context: Bool) {
        let direct = try? DirectChinese(directory: folder)
        let system = try? ChinesePrediction.load(directory: folder)
        return (direct != nil, system?.predict("周末").first == "综艺", direct?.hasQQ == true, system?.usesContext == true)
    }
    check(works() == (true, true, false, true), "只有 .bin、没有 QQ 表时独立中文和联想可用")
    try packed["qbqtc"]!.write(to: folder.appendingPathComponent("qbqtc.bin"))
    check(works() == (true, true, true, true), "有 QQ 表时一并读入")
    for (name, valid) in packed.sorted(by: { $0.key < $1.key }) {
        let file = folder.appendingPathComponent("\(name).bin")
        let expected = switch name {
        case "qbqtc": (true, true, false, true)
        case "context", "words": (true, true, false, false)   // 退回旧排序
        case "phrases", "t2ranking": (false, false, false, false)
        default: (false, true, false, true)
        }
        var badCRC = valid
        badCRC[valid.count / 2] ^= 0xff
        var oldVersion = Data(valid.dropLast(4))
        oldVersion[4] = 0
        PackedChecksum.append(to: &oldVersion)
        // CRC 正确，但条数比内容多。
        var badCount = Data(valid.prefix(5)) + Data(repeating: 0xff, count: 8) + Data([0x7f]) + valid.dropFirst(5).dropLast(4)
        PackedChecksum.append(to: &badCount)
        var cut = Data(valid.prefix(valid.count / 2))
        PackedChecksum.append(to: &cut)
        for (reason, bytes) in [("CRC 不匹配", badCRC), ("截断", Data(valid.prefix(valid.count / 2))), ("空文件", Data()),
                                ("版本不对", oldVersion), ("条数过大", badCount), ("内容不全", cut), ("缺失", nil)] as [(String, Data?)] {
            if let bytes { try bytes.write(to: file) } else { try FileManager.default.removeItem(at: file) }
            var now = works()
            if name != "qbqtc" { now.qq = false }
            check(now == expected, "中文表 \(name) \(reason) 时只停用依赖它的功能")
        }
        try valid.write(to: file)
    }
}
