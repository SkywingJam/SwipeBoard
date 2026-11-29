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
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    print(String(format: "App 资源验证耗时 %.3f 秒", elapsed))
    return true
}
