import Foundation
import SwipeCore

func verifyAppResources(app: URL, source: URL) throws -> Bool {
    let start = ProcessInfo.processInfo.systemUptime
    guard let resources = Bundle(url: app)?.resourceURL else {
        print("找不到 App 资源目录：\(app.path)")
        return false
    }
    let names = ["words-en", "pinyin-zh", "bigrams-en"]
    let bundled = try FileManager.default.contentsOfDirectory(atPath: resources.path)
    guard names.allSatisfy({ bundled.contains("\($0).bin") }),
          !bundled.contains(where: { $0.hasSuffix(".txt") }) else {
        print("App 资源目录应包含三份 .bin，不能包含 .txt：\(resources.path)")
        return false
    }
    // 从 App 的资源目录按启动时的路径加载，和用源文本现建的比：逐条核对内容，再比整份数据的字节。
    func load(_ name: String, _ resources: URL?, _ source: URL?) throws -> PathDecoder {
        try Lexicon.loadDecoder(named: name, resourceDirectory: resources, sourceDirectory: source)
    }
    let words = try Lexicon.loadEntries(from: source.appendingPathComponent("words-en.txt"))
    for name in ["words-en", "pinyin-zh"] {
        let packed = try load(name, resources, nil), built = try load(name, nil, source)
        let rows = name == "words-en" ? words : try Lexicon.loadEntries(from: source.appendingPathComponent("\(name).txt"))
        guard lexiconMismatch(packed, rows) == 0, packed.lexiconImage.data == built.lexiconImage.data else {
            print("\(name).bin 和源文本不一致")
            return false
        }
        print("\(name).bin：\(rows.count) 条与源文本一致")
        guard name == "words-en" else { continue }
        let bigrams = try Lexicon.loadBigrams(from: source.appendingPathComponent("bigrams-en.txt"))
        try Lexicon.installBigrams(named: "bigrams-en", into: packed, resourceDirectory: resources, sourceDirectory: nil)
        built.setBigrams(bigrams)
        guard bigramMismatch(packed, bigrams, words) == 0, packed.bigramImage?.data == built.bigramImage?.data else {
            print("bigrams-en.bin 和源文本不一致")
            return false
        }
        print("bigrams-en.bin：\(bigrams.count) 条与源文本一致")
    }
    let dir = resources.appendingPathComponent("Chinese")
    guard try !FileManager.default.contentsOfDirectory(atPath: dir.path).contains(where: { $0.hasSuffix(".json") }) else {
        print("App 的独立中文资源应为 .bin，不能包含 .json：\(dir.path)")
        return false
    }
    for name in PackedChinese.names {
        let mismatch = try PackedChinese.mismatch(Data(contentsOf: dir.appendingPathComponent("\(name).bin")),
                                                  json: source.appendingPathComponent("Chinese/\(name).json"))
        guard mismatch == 0 else {
            print("Chinese/\(name).bin 和源文件不一致：\(mismatch) 处")
            return false
        }
    }
    print("独立中文 \(PackedChinese.names.count) 份表与源文件一致")
    let chinese = try DirectChinese(directory: dir)
    let hasQQ = FileManager.default.fileExists(atPath: dir.appendingPathComponent("qbqtc.bin").path)
    guard chinese.hasQQ == hasQQ, chinese.prediction.predict("周末").contains("综艺"),
          chinese.prediction.predict("周末综艺").contains("推荐"),
          chinese.prediction.usesContext else {
        print("独立中文资源不可用")
        return false
    }
    print("独立中文词表可用，含本地 QBQTC 统计：\(hasQQ)")
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    print(String(format: "App 资源验证耗时 %.3f 秒", elapsed))
    return true
}
