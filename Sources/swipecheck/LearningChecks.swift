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

func checkWordPairLearning() throws {
    print("\n[个人英文词对]")
    let decoder = PathDecoder(entries: ["hello", "helo", "world", "there", "again", "weather"].map {
        ($0, $0 == "helo" ? 4 : 5, nil)
    }, joiner: " ")
    decoder.setBigrams([("world", "there", 3), ("world", "again", 0.2), ("world", "weather", 0.1)])
    let baseline = decoder.nextWords(after: "world")
    let ranked = ["there", "again", "helo"]
    let words = UserLexicon(), pairs = UserLexicon()
    func teach() {
        words.learn(["world", "helo"], in: .english)
        pairs.learn(["WORLD", "HELO"], in: .english, after: nil)
    }
    func next(_ model: UserLexicon) -> [String] { decoder.nextWords(after: "WORLD", userLexicon: model) }
    teach()
    check(next(pairs) == baseline && baseline == ["there", "again", "weather"], "一次确认不影响下一词推荐")
    teach()
    check(next(pairs) == ranked, "两次确认才加入推荐，保留强语料后继，替换弱后继")
    func score(_ raw: String, text: String, context: String?, model: UserLexicon) -> Double? {
        decoder.recognize(idealPath(raw), limit: 30, context: context, userLexicon: model)
            .first { $0.text == text }?.score
    }
    func improvement(_ raw: String, text: String, context: String?) -> Double {
        guard let base = score(raw, text: text, context: context, model: words),
              let personal = score(raw, text: text, context: context, model: pairs) else { return -.infinity }
        return personal - base
    }
    let within = improvement("worldhelo", text: "world helo", context: nil)
    let across = improvement("helo", text: "helo", context: "world")
    check(within > 0 && abs(across - within * 0.65) < 1e-8,
          "词对降低首词和笔内后继的代价，跨笔保留 65% 混合权重")
    check(improvement("helo", text: "helo", context: nil) == 0, "没有上一词时首词不使用词对加分")

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("words.json")
    func storedPairs() throws -> [String: Int] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return Dictionary(uniqueKeysWithValues: (json?["englishPairs"] as? [[String: Any]] ?? []).compactMap { item in
            guard let pair = item["words"] as? [String: String], let a = pair["previous"], let b = pair["next"],
                  let count = item["count"] as? Int else { return nil }
            return ("\(a) \(b)", count)
        })
    }
    let loaded = UserLexicon()
    try pairs.save(to: url)
    try loaded.load(from: url)
    check(next(loaded) == ranked, "v2 保存重载后保留词对和推荐顺序")
    loaded.forget("helo", in: .english)
    check(next(loaded) == baseline, "忘记英文词时清除关联词对")
    try Data(#"{"version":1,"english":{"helo":2},"pinyin":{"ni":1}}"#.utf8).write(to: url)
    try loaded.load(from: url)
    check(loaded.learnedCount == 2 && next(loaded) == baseline, "v1 保留原词计数并从空词对开始")
    try loaded.save(to: url)
    let migrated = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    check(migrated?["version"] as? Int == 2 && (migrated?["englishPairs"] as? [Any])?.isEmpty == true
          && migrated?["english"] as? [String: Int] == ["helo": 2]
          && migrated?["pinyin"] as? [String: Int] == ["ni": 1], "保存 v1 时写成 v2 并保留中英文计数")
    let corrupt = Data(#"{"version":2,"english":{},"pinyin":{},"englishPairs":[{"words":{"previous":"world","next":"helo"},"count":9}]}"#.utf8)
    try corrupt.write(to: url)
    var rejected = false
    do { try loaded.load(from: url) } catch { rejected = true }
    let original = try Data(contentsOf: url)
    check(rejected && loaded.learnedCount == 2 && original == corrupt, "损坏的 v2 文件读取失败，保留现有词库和原始文件")

    for _ in 0..<10 { pairs.learn(["world", "helo", "world", "helo"], in: .english, after: nil) }
    pairs.learn(["world", "bad1", "hello"], in: .english, after: nil)
    pairs.learn(["wo", "de"], in: .pinyin, after: nil)
    try pairs.save(to: url)
    let capped = try storedPairs()
    check(capped == ["world helo": 8, "helo world": 8], "计数上限为八，忽略非法端点和拼音词对")
    loaded.clear()
    loaded.learn(["world", "helo", "world", "helo"], in: .english, after: nil)
    try loaded.save(to: url)
    let deduplicated = try storedPairs()
    check(deduplicated["world helo"] == 1, "一次确认里的重复词对只记一次")
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
    for i in 0..<512 {
        let suffix = "\(alphabet[i / 26])\(alphabet[i % 26])"
        loaded.learn(["world", "word" + suffix], in: .english, after: nil)
    }
    try loaded.save(to: url)
    let bounded = try storedPairs()
    check(bounded.count == 512 && bounded["world helo"] == nil && bounded["world wordaa"] == 1,
          "满 512 条时淘汰最久未确认的词对")
    try pairs.load(from: url)
    pairs.learn(["world", "wordaa"], in: .english, after: nil)
    pairs.learn(["world", "newword"], in: .english, after: nil)
    try pairs.save(to: url)
    let reloaded = try storedPairs()
    check(reloaded.count == 512 && reloaded["world wordaa"] == 2 && reloaded["world wordab"] == nil
          && reloaded["world newword"] == 1, "重载后保留淘汰顺序，再次确认的词对移到队尾")

    let sink = RecordingSink()
    let controller = InputController(sink: sink, recognizer: decoder)
    var secure: Bool? = false
    controller.wordLearningIsSecure = { secure }
    func swipe(_ word: String) { controller.swipe(idealPath(word)) }
    func space() { controller.tap(special(.space)) }
    func backspace() { controller.tap(special(.backspace)) }
    func confirm(_ word: String) {
        swipe(word)
        space()
    }
    func type(_ word: String) {
        for letter in word { controller.tap(key(letter)) }
        space()
    }
    func events() throws -> [String: Int] {
        try controller.saveLearnedWords(to: url)
        return try storedPairs()
    }

    confirm("world")
    swipe("helo")
    let alternate = controller.candidates.firstIndex(of: "helo")
    check(alternate.map { $0 > 0 } == true, "点选词对检查确实有一个非首选候选")
    if let alternate { controller.pickCandidate(alternate) }
    space()
    let picked = try events()
    check(picked == ["world helo": 1], "点选后接受时用最终候选建立词对")
    controller.breakContext()
    confirm("world")
    swipe("again")
    backspace()
    type("helo")
    let typed = try events()
    check(typed == ["world helo": 2], "整词退格后手打改正，用原来已确认的上一词")
    controller.breakContext()
    confirm("world")
    swipe("again")
    backspace()
    confirm("helo")
    let reswiped = try events()
    check(reswiped == ["world helo": 3], "重滑改正只确认一次词对")
    for _ in 0..<2 {
        controller.breakContext()
        confirm("world")
        swipe("helo")
        backspace()
    }
    let rejectedPairs = try events()
    check(rejectedPairs == ["world helo": 1], "每次紧接整词退格对实际删掉的词对扣一票")
    controller.breakContext()
    confirm("world")
    controller.tap(key("."))
    confirm("again")
    let boundary = try events()
    check(boundary == rejectedPairs, "句末标点不会被跨过学习词对")

    controller.breakContext()
    confirm("world")
    confirm("helo")
    controller.breakContext()
    confirm("world")
    check(controller.predictions == ranked, "输入控制器显示个人词对推荐")
    secure = true
    let textBeforeClick = sink.text
    controller.pickPrediction(2)
    check(controller.predictions.isEmpty && sink.text == textBeforeClick, "密码框拒绝之前显示的个人推荐")
    for state: Bool? in [true, nil] {
        controller.breakContext()
        secure = state
        confirm("world")
        check(controller.predictions == baseline, "密码框或未知焦点只显示语料推荐（\(String(describing: state))）")
        swipe("helo")
        secure = false
        space()
    }
    controller.breakContext()
    confirm("world")
    controller.suppressOutput = true
    check(controller.predictions.isEmpty, "采样开始时移除个人推荐")
    confirm("helo")
    controller.suppressOutput = false
    let safe = try events()
    check(safe == ["world helo": 2], "安全状态和采样共用原有门控，不保存或补记词对")

    controller.breakContext()
    confirm("world")
    var finish: (() -> Void)?
    controller.runRecognition = { work, done in
        let result = work()
        finish = { done(result) }
    }
    swipe("helo")
    controller.invalidateWordLearningContext()
    finish?()
    space()
    let stale = try events()
    check(finish != nil && stale == safe, "焦点重新判定后，迟到的识别结果不会延续原词对")
}
