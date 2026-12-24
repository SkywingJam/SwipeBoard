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
    for name in names {
        let text = source.appendingPathComponent("\(name).txt")
        let mismatch: Int
        let count: Int
        if name == "bigrams-en" {
            let packed = try Lexicon.loadBigrams(named: name, resourceDirectory: resources, sourceDirectory: nil)
            mismatch = try bigramMismatch(packed, Lexicon.loadBigrams(from: text))
            count = packed.count
        } else {
            let packed = try Lexicon.loadEntries(named: name, resourceDirectory: resources, sourceDirectory: nil)
            mismatch = try lexiconMismatch(packed, Lexicon.loadEntries(from: text))
            count = packed.count
        }
        guard mismatch == 0 else {
            print("\(name).bin 和源文本不一致：\(mismatch) 处")
            return false
        }
        print("\(name).bin：\(count) 条与源文本一致")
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
    print("独立中文五份表与源文件一致")
    let chinese = try DirectChinese(directory: dir)
    let hasQQ = FileManager.default.fileExists(atPath: dir.appendingPathComponent("qbqtc.bin").path)
    guard chinese.hasQQ == hasQQ, chinese.prediction.predict("周末").contains("综艺"),
          chinese.prediction.predict("周末综艺").contains("推荐") else {
        print("独立中文资源不可用")
        return false
    }
    print("独立中文词表可用，含本地 QBQTC 统计：\(hasQQ)")
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    print(String(format: "App 资源验证耗时 %.3f 秒", elapsed))
    return true
}
