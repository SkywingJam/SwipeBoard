import Foundation
import SwipeCore

func checkWordLearning() throws {
    print("\n[个人词库]")
    let path = idealPath("helo")
    let decoder = PathDecoder(entries: [("hello", 5, nil), ("helo", 4, nil), ("zeldania", 1, nil)], joiner: " ")
    let model = UserLexicon()
    func first(_ decoder: PathDecoder, _ model: UserLexicon) -> String? {
        decoder.recognize(path, limit: 1, userLexicon: model).first?.text
    }
    check(decoder.recognize(path) == decoder.recognize(path, userLexicon: model),
          "空个人词库与关闭学习的候选和分数一致")
    check(first(decoder, model) == "hello", "近形词检查的原首选是 hello")
    model.learn(["HELO", "helo"], in: .english)
    check(first(decoder, model) == "helo", "确认提高近形词的排名")

    let strong = PathDecoder(entries: [("hello", 1000, nil), ("helo", 1, nil)], joiner: " ")
    check(first(strong, model) == "hello", "一次确认仍保留强先验的首选")
    model.reject(["helo"], in: .english)
    check(first(decoder, model) == "hello", "刚滑出又删除抵消一票，同笔的重复单元只记一次")

    let wordPath = idealPath("zelda")
    func hasNewWord(_ model: UserLexicon) -> Bool {
        decoder.recognize(wordPath, userLexicon: model).contains { $0.text == "zelda" }
    }
    model.learn(["zelda"], in: .english)
    check(!hasNewWord(model), "词表外的英文词观察一次还不能滑出")
    model.learn(["zelda"], in: .english)
    check(hasNewWord(model), "词表外英文词观察两次进入前缀树，已有前缀也能成词")

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("words.json")
    let restored = UserLexicon()
    try restored.load(from: url)
    check(!hasNewWord(restored), "首次启动没有词库文件时使用空词库")

    model.learn(["helo"], in: .english)
    model.learn(["zongyi"], in: .pinyin)
    try model.save(to: url)
    try restored.load(from: url)
    let zh = PathDecoder(entries: [("zongyyi", 5, "宗义"), ("zongyi", 3, "综艺")], joiner: "")
    let zhPath = idealPath("zongyi")
    func firstZh(_ model: UserLexicon) -> String? {
        zh.recognize(zhPath, limit: 1, userLexicon: model).first?.text
    }
    check(hasNewWord(restored) && first(decoder, restored) == "helo" && firstZh(restored) == "zongyi",
          "保存和载入保留英文排序、新词和拼音排序")
    restored.forget("ZELDA", in: .english)
    check(!hasNewWord(restored) && first(decoder, restored) == "helo" && firstZh(restored) == "zongyi",
          "忘记一个英文词只移除该词")
    restored.clear()
    try restored.save(to: url)
    try model.load(from: url)
    check(first(decoder, model) == "hello" && firstZh(model) == "zongyyi" && !hasNewWord(model),
          "清空后保存并重新载入，中英文都恢复原排序")

    let controller = InputController(sink: RecordingSink(), languages: [
        Language(label: "EN", kind: .english, recognizer: decoder),
        Language(label: "中", kind: .pinyin, recognizer: zh),
    ])
    func type(_ word: String) {
        for c in word { controller.tap(key(c)) }
        controller.tap(special(.space))
    }
    func storedCounts(_ kind: String) throws -> [String: Int] {
        try controller.saveLearnedWords(to: url)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return json?[kind] as? [String: Int] ?? [:]
    }

    type("zelda")
    var secure: Bool? = false
    controller.wordLearningIsSecure = { secure }
    controller.swipe(path)
    check(controller.candidates.first == "hello", "输入控制器从空词库开始识别")
    if let i = controller.candidates.firstIndex(of: "helo") { controller.pickCandidate(i) }
    controller.tap(special(.space))
    check(controller.previewWork(path)()?.text == "helo", "输入控制器从点选学习，预览使用同一词库")
    controller.swipe(path)
    controller.tap(special(.backspace))
    check(controller.previewWork(path)()?.text == "hello", "输入控制器在整词退格时扣分")
    controller.swipe(path)
    controller.tap(special(.backspace))
    type("zelda")
    let firstCorrection = try storedCounts("english")
    check(firstCorrection["zelda"] == 1, "关闭学习期间的手打没有入库，多笔删后手打只记一次")
    type("zelda")
    check(controller.previewWork(wordPath)()?.text == "zelda", "独立手打也能补足新词门槛")

    secure = true
    type("secret")
    controller.swipe(path)
    secure = false
    controller.tap(special(.space))
    controller.swipe(path)
    secure = nil
    controller.tap(special(.space))
    controller.suppressOutput = true
    secure = false
    type("sample")
    controller.suppressOutput = false
    let afterSecure = try storedCounts("english")
    check(afterSecure == ["zelda": 2], "密码框、未知焦点和采样输入不进入词库，切回普通输入也不补记")

    controller.selectLanguage(1)
    controller.swipe(zhPath)
    let staleConfirmation = controller.systemCandidateConfirmation()
    if let i = controller.candidates.firstIndex(of: "zongyi") { controller.pickCandidate(i) }
    staleConfirmation?()
    let beforePick = try storedCounts("pinyin")
    check(beforePick.isEmpty, "迟到的系统点选回调不确认已经改过的拼音")
    let confirmation = controller.systemCandidateConfirmation()
    confirmation?()
    confirmation?()
    controller.breakContext()
    let afterPick = try storedCounts("pinyin")
    check(afterPick == ["zongyi": 1] && controller.previewWork(zhPath)()?.text == "zongyi",
          "系统拼音候选成功上屏后确认拼音一次，重复通知不加分")
    controller.forgetLearnedWord("zongyi", in: .pinyin)
    check(controller.previewWork(zhPath)()?.text == "zongyyi", "输入控制器忘词后恢复原排序")
    try controller.loadLearnedWords(from: url)
    check(controller.previewWork(zhPath)()?.text == "zongyi", "输入控制器直接载入保存的拼音词库")
    controller.clearLearnedWords()
    check(controller.previewWork(zhPath)()?.text == "zongyyi", "输入控制器清空后恢复拼音原排序")
    for c in "zongyi" { controller.tap(key(c)) }
    let typedConfirmation = controller.systemCandidateConfirmation()
    typedConfirmation?()
    check(controller.previewWork(zhPath)()?.text == "zongyi", "系统候选确认也能学习手打拼音")
}
