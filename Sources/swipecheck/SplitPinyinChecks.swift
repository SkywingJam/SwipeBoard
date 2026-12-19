import Foundation
import SwipeCore

func checkSplitPinyin() throws {
    print("\n[中文分笔学习]")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("words.json")
    // 重复字母轨迹相同，用词频控制原首选，确认一次整词才足以翻转。
    let decoder = PathDecoder(entries: [
        ("zongyyi", 50, "宗义"), ("zongyi", 25, "综艺/总以"), ("zong", 1, "总/纵"), ("yi", 1, "一/以")
    ], joiner: "")
    check(decoder.learningUnits(for: "zongyi", units: ["zong", "yi"]) == ["zongyi"],
          "一笔拆成两段但命中词表时，确认和退格都按整词处理")
    check(decoder.learningUnits(for: "yizong", units: ["yi", "zong"]) == ["yi", "zong"],
          "拼接后没有对应词条时保留原分段")
    do {
        let parts = PathDecoder(entries: [("ni", 9, nil), ("hao", 8, nil), ("ma", 7, nil)], joiner: "")
        let model = UserLexicon()
        for _ in 0..<8 { model.learn(["ni", "hao"], in: .pinyin) }
        let single = 0.65 * log(9.0)
        for (text, expected) in [("ni", single), ("nihao", single), ("nihaoma", single * 2 / 3), ("nini", single / 2)] {
            let path = SwipeRecognizer.keyPath(for: text)
            func score(_ lexicon: UserLexicon?) -> Double {
                parts.recognize(path, limit: 10, userLexicon: lexicon).first { $0.text == text }?.score ?? .nan
            }
            let delta = score(model) - score(nil)
            check(abs(delta - expected) < 1e-8, "拼音 \(text) 的个人加分按段平均，重复单元只计一次，实得 \(delta)")
        }
    }
    let sink = RecordingSink()
    let c = InputController(sink: sink, languages: [Language(label: "中", kind: .pinyin, recognizer: decoder)])
    var secure: Bool? = false
    c.wordLearningIsSecure = { secure }
    func counts() throws -> [String: Int] {
        try c.saveLearnedWords(to: url)
        let words = UserLexicon()
        try words.load(from: url)
        return words.snapshot(in: .pinyin).words
    }
    func swipe(_ text: String) { c.swipe(idealPath(text)) }
    func split() { swipe("zong"); swipe("yi") }
    func separate(_ first: String = "综", _ second: String = "艺") {
        swipe("zong")
        c.systemCandidateSelection()(first)
        swipe("yi")
        c.systemCandidateSelection()(second)
    }
    let path = idealPath("zongyi")
    check(c.previewWork(path)()?.text == "zongyyi", "分笔前整词轨迹的首选是 zongyyi")
    split()
    check(sink.text == "zongyi" && c.candidates.first == "yi", "分两笔直接发出 zong 和 yi")
    let select = c.systemCandidateSelection()
    select("综艺")
    select("综艺")
    let learned = try counts()
    check(learned == ["zongyi": 1] && sink.text == "zongyi", "点综艺只学一次整词，不多发字，实得 \(learned)")
    try c.loadLearnedWords(from: url)
    swipe("zongyi")
    check(c.candidates.first == "zongyi" && sink.text == "zongyizongyi",
          "重载后下一笔首选和输出为 zongyi，实得 \(c.candidates) / \(sink.text)")
    c.breakContext()
    c.clearLearnedWords()
    separate()
    check(try counts()["zongyi"] == nil, "分别选综、艺仅出现一次时不学整词")
    separate("总", "以")
    check(try counts()["zongyi"] == nil, "总以和综艺不能凑成两次相同的选字")
    separate()
    check(try counts()["zongyi"] == 1, "分别选综、艺重复两次才给整词记一次")

    c.clearLearnedWords()
    swipe("zongyi")
    c.tap(special(.backspace))
    split()
    c.systemCandidateSelection()("综艺")
    check(try counts() == ["zongyi": 1], "整笔退格后拆开重滑，仍只学一次整词")
    for title in ["综", "宗义", nil] as [String?] {
        c.clearLearnedWords()
        split()
        c.systemCandidateSelection()(title)
        check(try counts() == ["zong": 1, "yi": 1], "只选部分、词条不匹配或没有标题时沿用单笔学习：\(title ?? "回退")")
    }
    for action in [KeyAction.enter, .space, .char("1")] {
        c.clearLearnedWords()
        split()
        c.tap(special(action))
        check(try counts() == ["zong": 1, "yi": 1], "按键确认不推断整词，保留两笔计数：\(action)")
    }
    c.clearLearnedWords()
    split()
    let late = c.systemCandidateSelection()
    c.invalidateWordLearningContext()
    swipe("yi")
    late("综艺")
    check(try counts()["zongyi"] == nil && c.candidates.first == "yi", "旧选字回调不会学整词或清掉新一笔")
    for state in [true, nil] as [Bool?] {
        c.clearLearnedWords()
        split()
        let finish = c.systemCandidateSelection()
        secure = state
        finish("综艺")
        secure = false
        check(try counts()["zongyi"] == nil, "选字期间焦点变为密码框或未知时不学整词：\(String(describing: state))")
    }
    c.clearLearnedWords()
    separate()
    swipe("zong")
    c.systemCandidateSelection()("综")
    c.moveCursor(by: -1)
    swipe("yi")
    c.systemCandidateSelection()("艺")
    check(try counts()["zongyi"] == nil, "移动光标后不跨位置合并单字")
    c.clearLearnedWords()
    separate()
    check(try counts()["zongyi"] == nil, "清除词库也清除待重复的单字组合")
    swipe("zong")
    c.systemCandidateSelection()("综")
    c.invalidateWordLearningContext()
    swipe("yi")
    c.systemCandidateSelection()("艺")
    check(try counts()["zongyi"] == nil, "切换输入框后不跨框合并单字")
    c.clearLearnedWords()
    swipe("zong")
    c.tap(special(.space))
    swipe("yi")
    c.systemCandidateSelection()("综艺")
    check(try counts()["zongyi"] == nil, "空格前后的两笔不能合并")
    c.clearLearnedWords()
    secure = true
    split()
    secure = false
    c.systemCandidateSelection()("综艺")
    check(try counts().isEmpty, "回到普通输入框不补学密码框的两笔")
    c.clearLearnedWords()
    c.suppressOutput = true
    split()
    c.systemCandidateSelection()("综艺")
    c.suppressOutput = false
    check(try counts().isEmpty, "采样模式不学习分笔拼音")

    // 用随包词表检查原先不进前三的整词。先点回 zong，再滑 yi。
    let full = PathDecoder(entries: try Lexicon.loadEntries(named: "pinyin-zh"), joiner: "")
    let output = RecordingSink()
    let actual = InputController(sink: output, languages: [Language(label: "中", kind: .pinyin, recognizer: full)])
    actual.wordLearningIsSecure = { false }
    func input(_ spelling: String) {
        actual.swipe(idealPath(spelling))
        if let i = actual.candidates.firstIndex(of: spelling) { actual.pickCandidate(i) }
    }
    let before = full.recognize(path, limit: 4).map(\.text)
    for n in 1...2 {
        input("zong")
        input("yi")
        actual.systemCandidateSelection()("综艺")
        try actual.saveLearnedWords(to: url)
        let words = UserLexicon()
        try words.load(from: url)
        let after = full.recognize(path, limit: 4, userLexicon: words).map(\.text)
        check(words.snapshot(in: .pinyin).words == ["zongyi": n] && output.text == String(repeating: "zongyi", count: n)
              && after.prefix(3).contains("zongyi") && (n < 2 || after.first == "zongyi"),
              "内置词表第 \(n) 次分笔确认，学习前 \(before)，学习后 \(after)，输出 \(output.text)")
    }
    input("shi")
    input("pin")
    actual.systemCandidateSelection()("视频")
    input("dian")
    input("shi")
    input("ju")
    actual.systemCandidateSelection()("电视剧")
    try actual.saveLearnedWords(to: url)
    let saved = UserLexicon()
    try saved.load(from: url)
    let final = saved.snapshot(in: .pinyin).words
    check(final["shipin"] == 1, "也识别词表第二个汉字提示「食品/视频」")
    check(final["dianshiju"] == 1 && final["shi"] == nil && output.text.hasSuffix("shipindianshiju"),
          "连续三笔点选电视剧只记整词，实得 \(final)")
}
