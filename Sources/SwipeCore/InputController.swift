import Foundation
import CoreGraphics

/// 把文字送进当前 App 的通道。App 里用模拟按键，自检里用记录器。
public protocol TextSink: AnyObject {
    func insert(_ text: String)
    func deleteBackward(_ count: Int)
    func pressReturn()
    /// 光标左移（负数）或右移（正数）若干字符。
    func moveCursor(by steps: Int)
    /// 往前删掉 count 个词（作为一步操作，便于一次撤销）。
    func deleteWords(_ count: Int)
    /// 选区按词扩大（正数，往回多选几个词）或缩小（负数）。用于滑动删词时实时预览。
    func extendSelectionByWords(_ delta: Int)
    /// 取消选区，光标回到选区末尾（→ 键）。
    func collapseSelection()
    /// 删除当前选区。
    func deleteSelection()
    /// 撤销（⌘Z）。
    func undo()
    /// 重做（⌘⇧Z）。
    func redo()
}

public enum ShiftState: Equatable {
    case off, once, locked
}

/// 一种输入语言：用哪个词表识别、怎么处理空格。
public struct Language {
    public enum Kind: Equatable {
        /// 直接输出单词，词与词之间自动补空格。
        case english
        /// 输出拼音字母，交给系统拼音输入法转汉字；不补空格（空格会让输入法上屏）。
        case pinyin
    }

    public let label: String
    public let kind: Kind
    public let recognizer: StrokeRecognizer

    public init(label: String, kind: Kind, recognizer: StrokeRecognizer) {
        self.label = label
        self.kind = kind
        self.recognizer = recognizer
    }
}

/// 输入过程中的事件，给测试平台记录用。
public enum InputEvent {
    /// 一次滑动：键盘坐标（键宽 = 1）、每个点距按下的毫秒数、识别出的候选、实际输出的文字。
    case stroke(points: [CGPoint], times: [Double], language: String, candidates: [SwipeCandidate], committed: String?)
    /// 点了一个键（point 是键盘坐标，可能为空）。
    case tap(key: String, point: CGPoint?, language: String)
    /// 点了第 index 个候选。
    case pick(index: Int, text: String)
    case language(String)
    /// 在空格键上左右滑动移动光标。
    case cursor(steps: Int)
    /// 按住退格往左滑，一次删掉几个词。
    case deleteWords(count: Int)
    /// 点了下一个词推荐（插入的词）。
    case predict(String)
    /// 点了“撤销删除”。
    case undo
    /// 撤销后又点了“重做”（再删一次）。
    case redo
    /// 前后关系断了：在键盘外点了鼠标，或键盘收起。
    case contextBreak
}

/// 键盘的输入逻辑，不依赖界面。
///
/// 只知道自己打过的字，不读目标文本框的内容，所以“自动补空格”只根据自己的历史判断。
public final class InputController {
    public private(set) var layer: Layer = .letters
    public private(set) var shift: ShiftState = .off
    public private(set) var candidates: [String] = []
    /// 下一个词推荐（英文）：点了空格或逗号、分号、冒号之后，按前一个词给出最常接的几个词；
    /// 候选栏没有替换候选时显示。点一下插入（pickPrediction），接着推荐再下一个。
    public private(set) var predictions: [String] = []
    private var predictionsUseLearning = false
    /// 插入推荐的词前要不要先补空格（标点后、点过推荐后要补；点空格后不用）。
    private var predictionsNeedSpace = false
    /// 和 candidates 一一对应：显示用的拆分（如 “wo de”）和汉字提示。
    private var candidateInfo: [SwipeCandidate] = []
    private var candidateGeneration: Int?
    public private(set) var selectedCandidate: Int?
    public private(set) var languages: [Language]
    private var addedChinese = false
    private var chinese: ChineseComposition?
    private var systemPrediction: ChinesePrediction?
    /// 记住常打的整句。nil 时不记也不提示。
    package var chineseMemory: ChineseMemory?
    /// 系统拼音模式下，接着打下一段时先留住前面已确认的字。
    private var chineseCarry = ChineseComposition()
    private var canRemember: Bool {
        chineseMemory?.enabled == true && chineseMemory?.paused() == false && !suppressOutput && !directBlocked() && wordLearningIsSecure?() == false
    }

    /// 一句打完了：回车、句末标点、点到别处、收起键盘。退格、删词和移动光标不算。
    private func finishPhrase() {
        chineseCarry = ChineseComposition()
        guard let memory = chineseMemory, let state = chinese, state.strokes.isEmpty, !state.truncated,
              !state.history.isEmpty, state.history.allSatisfy(\.learn) else { return }
        memory.learn(state.history.map(\.word))
        chinese?.history = []   // 同一句的几个收尾事件只记一次
    }

    private func carryChinese() {
        guard chineseMemory != nil, !usingDirectChinese, language.kind == .pinyin else { return }
        if let state = chinese, state.strokes.isEmpty { chineseCarry = state }
    }

    /// 不再往下接，但这句还没完：后面打的不算从头开始。
    private func breakChineseCarry(truncated: Bool = false) {
        let cut = truncated || chineseCarry.truncated || chinese?.truncated == true
        chineseCarry = ChineseComposition(truncated: cut)
    }

    /// 系统选字上屏了，但还没确认是哪几个字就开始打下一段。缺了这一段，前后不能接成一句。
    package func loseSystemCommit() {
        guard !usingDirectChinese, language.kind == .pinyin else { return }
        breakChineseCarry(truncated: true)
    }

    /// 当前这句不记了（忘掉句子、关掉学习、切换中文模式）。已确认的字和联想照旧。
    package func discardChinesePhrase() {
        for i in chineseCarry.history.indices { chineseCarry.history[i].learn = false }
        guard let state = chinese else { return }
        for i in state.history.indices { chinese?.history[i].learn = false }
    }
    package static let chinesePageSize = 8
    package var chinesePartial: Bool { (chinese?.consumed ?? 0) < (chinese?.strokes.count ?? 0) }
    package private(set) var directChinese: DirectChinese?
    package var directBlocked: () -> Bool = { false }
    package var usingDirectChinese: Bool { directChinese != nil && language.kind == .pinyin && !suppressOutput }
    package var chineseSpelling: String { chinese?.strokes.map(\.spelling).joined(separator: " ") ?? "" }
    package var chineseAtLimit: Bool { (chinese?.strokes.count ?? 0) >= 8 }
    package var chinesePage: Int { chinese?.page ?? 0 }
    package var chinesePages: Int { ((chinese?.choices.count ?? 0) + Self.chinesePageSize - 1) / Self.chinesePageSize }
    package private(set) var chineseRevision = 0
    public private(set) var languageIndex = 0
    public var language: Language { languages[languageIndex] }
    public var currentLanguage: String { language.label }

    public var onChange: (() -> Void)?
    /// 语言切换后调用，App 用它切换系统输入法。
    public var onLanguageChange: ((Language) -> Void)?
    /// 每个输入事件都会调用，测试平台用它记录完整的输入过程。
    public var onEvent: ((InputEvent) -> Void)?
    /// 为 true 时只识别、不往外发字（采样模式用）。
    public var suppressOutput = false {
        didSet { if suppressOutput != oldValue { invalidateWordLearningContext() } }
    }
    /// App 提供当前焦点的安全状态。只有明确返回 false（普通输入）才读写个人词库。
    /// 密码框、安全输入开启或焦点未知时返回 true 或 nil。未接入时关闭学习。
    public var wordLearningIsSecure: (() -> Bool?)? {
        didSet { invalidateWordLearningContext() }
    }
    /// 焦点重新判定时，App 撤下已经显示的实时首选。
    package var onClearSystemCandidates: (() -> Void)?
    public var onWordLearningContextInvalidated: (() -> Void)?
    private var focusGeneration = 0
    /// previewWork 与 guardLivePreview 在同一次主线程调度中交接这一份快照。
    private var previewFocus = (generation: 0, usesPersonalData: false)
    private let userLexicon = UserLexicon()
    private let learningLabeler = ImplicitLabeler()
    private var splitPinyin = SplitPinyinLearning()
    /// 最近确认的英文词。整词退格时保留，供随后的重滑或手打改正使用。
    private var confirmedLearningWord: String?
    private var canLearn: Bool { !usingDirectChinese && !suppressOutput && wordLearningIsSecure?() == false }
    private var personalDataGeneration: Int? {
        canLearn && language.recognizer is PathDecoder ? focusGeneration : nil
    }

    private func personalDataIsCurrent(_ generation: Int) -> Bool {
        generation == focusGeneration && canLearn
    }
    /// 识别在哪里跑。为空时在调用线程上同步识别（自检）；App 里放到后台队列，done 回主线程调用。
    /// 识别期间到来的操作（点键、下一笔、切换语言、收起等）按顺序排队，识别结果出字后再依次执行，
    /// 效果和同步识别完全一样，只是晚几十毫秒。点候选和“撤销删除”例外：它们针对的是屏幕上的旧候选，直接忽略。
    public var runRecognition: ((_ work: @escaping () -> [SwipeCandidate], _ done: @escaping ([SwipeCandidate]) -> Void) -> Void)?
    /// 正在后台识别一笔。
    public private(set) var isRecognizing = false
    private var deferred: [() -> Void] = []
    /// 识别的代号：取消（cancelPending）后，迟到的识别结果对不上，直接丢掉。
    private var recognitionGeneration = 0
    /// 队列被暂停的次数（App 切换系统输入法期间暂停，切完再执行排队的按键）。
    private var suspendCount = 0
    private var busy: Bool { isRecognizing || suspendCount > 0 }

    private let realSink: TextSink
    private var sink: TextSink { suppressOutput ? NullSink.shared : realSink }
    /// 最近一次滑动插入的词（不含前面的空格）；之后打了别的字就清空。
    private var swipedWord: String?
    /// 上一个打出的字符不是空格，下一次滑动前要补空格。
    private var lastWasWordChar = false
    private var lastShiftTap: Date?
    /// 刚在一个词后面点了空格（英文）。紧接着点句末标点时要先删掉这个空格。
    private var spaceAfterWord = false
    /// 点了这些标点时，会删掉前面紧跟在词后的空格（hello + 空格 + . → hello.）。
    private static let attachingPunctuation: Set<Character> = [".", ",", "?", "!", ";", ":", ")"]
    /// 最近一个完整的词（英文），作为下一笔的上下文。打了字母、标点、回车或移动光标后清空。
    private var swipeContext: (word: String, generation: Int?)?
    private var contextWord: String? {
        guard let swipeContext, swipeContext.generation.map(personalDataIsCurrent) != false else { return nil }
        return swipeContext.word
    }

    public init(sink: TextSink, languages: [Language]) {
        precondition(!languages.isEmpty)
        self.realSink = sink
        self.languages = languages
        learningLabeler.onLearningEvidence = { [weak self] evidence in self?.learn(evidence) }
    }

    public convenience init(sink: TextSink, recognizer: StrokeRecognizer) {
        self.init(sink: sink, languages: [Language(label: "EN", kind: .english, recognizer: recognizer)])
    }

    /// 开始输入前载入。文件不存在时使用空词库。
    public func loadLearnedWords(from url: URL = UserLexicon.defaultURL) throws {
        try userLexicon.load(from: url)
        splitPinyin = SplitPinyinLearning()
        invalidateWordLearningContext()
    }

    /// 可在后台队列调用，退出前等这次保存结束。
    public func saveLearnedWords(to url: URL = UserLexicon.defaultURL) throws {
        try userLexicon.save(to: url)
    }

    /// 个人词库里有几项（英文词和拼音单元合计）。
    public var learnedWordCount: Int { userLexicon.learnedCount }

    public func clearLearnedWords() {
        splitPinyin = SplitPinyinLearning()
        invalidateWordLearningContext()
        userLexicon.clear()
    }

    public func forgetLearnedWord(_ word: String, in kind: Language.Kind) {
        if kind == .pinyin { splitPinyin = SplitPinyinLearning() }
        invalidateWordLearningContext()
        userLexicon.forget(word, in: kind)
    }

    /// 焦点重新判定时，撤下旧的个人候选和推荐，并作废在途的个人识别。
    public func invalidateWordLearningContext() {
        invalidateWordLearningContext(sameField: false)
    }

    package func invalidateWordLearningContext(sameField: Bool) {
        if !sameField { onClearSystemCandidates?(); finishPhrase() }
        if !sameField && (chinese != nil || (usingDirectChinese && busy)) {
            cancelPending()
            clearSwipe()
            onChange?()
        }
        focusGeneration &+= 1
        learningLabeler.handle(.contextBreak)
        let hadPersonalSuggestions = candidateGeneration != nil || predictionsUseLearning
        if candidateGeneration != nil { clearCandidates() }
        if predictionsUseLearning {
            // 中文只撤下记住的句子，留着语料的联想。
            predictions = chinese.map { chinesePredictions($0, personal: false).words } ?? []
            predictionsUseLearning = false
            if chinese != nil { chineseRevision &+= 1 }
        }
        if swipeContext?.generation != nil { swipeContext = nil }
        onWordLearningContextInvalidated?()
        if hadPersonalSuggestions { onChange?() }
    }

    /// 发起系统拼音候选点选前取回调。成功上屏后在主线程调用回调，须在 breakContext 前。
    /// 点选过程中来了新输入或焦点变了，回调就作废。只记录拼音。
    public func systemCandidateConfirmation() -> (() -> Void)? {
        guard !usingDirectChinese, language.kind == .pinyin, !busy, canLearn else { return nil }
        let revision = learningLabeler.revision
        return { [weak self] in
            guard let self, !self.busy, self.learningLabeler.revision == revision else { return }
            _ = self.confirmPinyin(title: nil)
        }
    }

    /// 点选开始时取得回调。nil 表示只能按原来的规则逐笔学习（如数字键回退）。
    package func systemCandidateSelection() -> (String?) -> Void {
        let revision = learningLabeler.revision
        let eligible = language.kind == .pinyin && !busy && canLearn
        return { [weak self] title in
            guard let self, !self.busy, self.learningLabeler.revision == revision else { return }
            let single = eligible ? self.confirmPinyin(title: title) : nil
            // 系统选字已作废旧按钮，仍在同一输入框等待剩余候选或联想。
            self.breakContext(sameField: true)
            // 只有明确点中的单字能跨过这次选字，其他上下文中断一律丢弃。
            self.splitPinyin.previous = single
        }
    }

    private func confirmPinyin(title: String?) -> SplitPinyinLearning.Single? {
        guard canLearn, let decoder = language.recognizer as? PathDecoder else {
            learningLabeler.handle(.contextBreak)
            return nil
        }
        learningLabeler.acceptSystemCandidate()
        return splitPinyin.finish(title: title, decoder: decoder, lexicon: userLexicon)
    }

    private func publish(_ event: InputEvent, allowLearning: Bool = true, sameField: Bool = false) {
        switch event {
        case .contextBreak:
            invalidateWordLearningContext(sameField: sameField)
        case .cursor, .deleteWords, .undo, .redo, .language, .predict:
            learningLabeler.handle(.contextBreak)
        default:
            if allowLearning, canLearn {
                learningLabeler.handle(event)
                if language.kind == .pinyin, case .tap = event {
                    splitPinyin.flush(into: userLexicon)
                }
            } else {
                learningLabeler.handle(.contextBreak)
            }
        }
        onEvent?(event)
    }

    private func learn(_ evidence: ImplicitLabeler.LearningEvidence) {
        guard let decoder = language.recognizer as? PathDecoder else {
            splitPinyin.reset()
            confirmedLearningWord = nil
            return
        }
        let units: [String]
        switch evidence {
        case let .confirmed(label, parts):
            units = decoder.learningUnits(for: label, units: parts)
            if language.kind == .pinyin {
                splitPinyin.append(units, lexicon: userLexicon)
                return
            }
        case let .deleted(label, parts):
            if language.kind == .pinyin { splitPinyin.flush(into: userLexicon) }
            userLexicon.reject(decoder.learningUnits(for: label, units: parts), in: language.kind,
                               after: confirmedLearningWord)
            return
        case let .typed(label):
            guard UserLexicon.isUnit(label) else { confirmedLearningWord = nil; return }
            units = decoder.learningUnits(for: label)
        case .boundary:
            // 回车、句末标点会在同一次按键中先确认再断句，不能丢掉已确认的各笔。
            if splitPinyin.hasStrokes && canLearn {
                splitPinyin.flush(into: userLexicon)
            } else {
                splitPinyin.reset()
            }
            confirmedLearningWord = nil
            return
        }
        userLexicon.learn(units, in: language.kind, after: confirmedLearningWord)
        if language.kind == .english, let last = units.last?.lowercased(), UserLexicon.isUnit(last) {
            confirmedLearningWord = last
        } else {
            confirmedLearningWord = nil
        }
    }

    // 在主线程取语言和安全状态；词库快照在后台实际解码时读取。
    private func recognitionWork(_ points: [CGPoint], limit: Int, times: [Double],
                                 useLearning: Bool, useContext: Bool = true) -> () -> [SwipeCandidate] {
        let recognizer = language.recognizer
        let context = useContext && language.kind == .english ? contextWord : nil
        let t = times.count == points.count ? times : nil
        if useLearning, let decoder = recognizer as? PathDecoder {
            let lexicon = userLexicon
            return { decoder.recognize(points, limit: limit, context: context, times: t, userLexicon: lexicon) }
        }
        return { recognizer.recognize(points, limit: limit, context: context, times: t) }
    }

    /// 第 i 个候选的汉字提示（拼音模式）。
    public func hint(at i: Int) -> String? {
        i < candidateInfo.count ? candidateInfo[i].hint : nil
    }

    /// 第 i 个候选的显示文字：拼音按单元用空格隔开，英文就是输出的文字。
    public func label(at i: Int) -> String {
        guard i < candidates.count else { return "" }
        if language.kind == .pinyin, i < candidateInfo.count { return candidateInfo[i].units.joined(separator: " ") }
        return candidates[i]
    }

    /// 直接切到第 index 种语言（测试平台按题目切换）。
    public func selectLanguage(_ index: Int) {
        if deferIfBusy({ [unowned self] in self.selectLanguage(index) }) { return }
        guard index < languages.count, index != languageIndex else { return }
        languageIndex = index
        clearSwipe()
        chineseCarry = ChineseComposition()
        lastWasWordChar = false
        onLanguageChange?(language)
        publish(.language(language.label))
        onChange?()
    }

    public func tap(_ key: Key, at point: CGPoint? = nil, now: Date = Date()) {
        if deferIfBusy({ [unowned self] in self.tap(key, at: point, now: now) }) { return }
        publish(.tap(key: key.label, point: point, language: language.label))
        if usingDirectChinese && handleChineseKey(key.action) { return }
        if !usingDirectChinese, key.action == .backspace, chinese?.history.last?.system == false,
           handleChineseKey(.backspace) { return }
        switch key.action {
        case .enter: finishPhrase()
        case .char(let c) where c.isASCII && c.isLetter: carryChinese()
        case .shift, .toggleLayer: break
        // 数字、还有拼音没选时的空格，会让系统自己选字上屏，不知道选了哪个。
        case .char(let c) where c.isNumber: breakChineseCarry(truncated: true)
        case .space where lastWasWordChar: breakChineseCarry(truncated: true)
        case .char, .space: chineseCarry = ChineseComposition()
        default: breakChineseCarry()
        }
        let wasSpaceAfterWord = spaceAfterWord
        spaceAfterWord = false
        switch key.action {
        case .char(let c):
            let s = applyShift(String(c))
            // 英文：滑完一个词再点字母或数字，是开始新词，先补空格；标点直接贴在词后。
            // 拼音：接着拼，不补空格。
            if language.kind == .english, swipedWord != nil, c.isLetter || c.isNumber { sink.insert(" ") }
            // 英文：词后点了空格又点句末标点，先删掉空格，标点贴在词后。
            if language.kind == .english, wasSpaceAfterWord, Self.attachingPunctuation.contains(c) {
                sink.deleteBackward(1)
            }
            sink.insert(s)
            consumeShift()
            lastWasWordChar = true
            // 逗号、分号、冒号后句子还在继续：保留前一个词，推荐下一个词（插入时先补空格）。
            let keep = Self.continuingPunctuation.contains(c) ? swipeContext : nil
            clearSwipe()
            if let keep {
                swipeContext = keep
                showPredictions(needSpace: true)
            }
        case .space:
            sink.insert(" ")
            let afterWord = lastWasWordChar && language.kind == .english
            lastWasWordChar = false
            // 空格不打断上下文：“thank” 空格 “you” 仍按 thank 判断下一个词。
            let keep = swipeContext
            clearSwipe()
            swipeContext = keep
            spaceAfterWord = afterWord
            showPredictions(needSpace: false)
        case .enter:
            sink.pressReturn()
            lastWasWordChar = false
            clearSwipe()
        case .backspace:
            if let w = swipedWord {
                // 滑出来的词一次删整个，和手机键盘一致。
                sink.deleteBackward(w.count)
                lastWasWordChar = false
            } else {
                sink.deleteBackward(1)
            }
            clearSwipe()
        case .shift:
            if shift == .once, let t = lastShiftTap, now.timeIntervalSince(t) < 0.4 {
                shift = .locked
            } else {
                shift = shift == .off ? .once : .off
            }
            lastShiftTap = now
        case .toggleLayer:
            layer = layer == .letters ? .symbols : .letters
        case .globe:
            let old = languageIndex
            languageIndex = (languageIndex + 1) % languages.count
            if languageIndex != old {
                clearSwipe()
                lastWasWordChar = false
                onLanguageChange?(language)
                publish(.language(language.label))
            }
        }
        onChange?()
    }

    /// 一次滑动结束。points 是键盘坐标（键宽 = 1），times 是每个点距按下的毫秒数（可省略）。
    /// 设置了 runRecognition 时在后台识别，出字和之后排队的操作等结果回来再做。
    public func swipe(_ points: [CGPoint], times: [Double] = []) {
        if deferIfBusy({ [unowned self] in self.swipe(points, times: times) }) { return }
        // 其他按键排队等待，焦点仍可能在后台识别期间改变。
        if usingDirectChinese && directBlocked() { breakContext(); return }
        if usingDirectChinese && chineseAtLimit { return }
        carryChinese()
        if !usingDirectChinese, chinese != nil { clearSwipe(); onChange?() }
        let personalGeneration = personalDataGeneration
        let work = recognitionWork(points, limit: usingDirectChinese ? 8 : 3, times: times, useLearning: personalGeneration != nil)
        let run = runRecognition ?? { work, done in done(work()) }
        isRecognizing = true
        recognitionGeneration += 1
        let generation = recognitionGeneration
        let learningRevision = learningLabeler.revision
        let complete: ([SwipeCandidate], Int?) -> Void = { [weak self] info, personalGeneration in
            guard let self, generation == self.recognitionGeneration else { return }
            self.isRecognizing = false
            self.finishSwipe(points, times: times, info: info,
                             personalGeneration: personalGeneration,
                             allowLearning: personalGeneration != nil && self.learningLabeler.revision == learningRevision)
            self.drainDeferred()
        }
        run(work) { [weak self] info in
            guard let self, generation == self.recognitionGeneration else { return }
            if let personalGeneration, !self.personalDataIsCurrent(personalGeneration) {
                // 焦点变了。保留这一笔和排队操作，在同一队列用通用词表重跑。
                if personalGeneration == self.focusGeneration { self.invalidateWordLearningContext() }
                let fallback = self.recognitionWork(points, limit: 3, times: times, useLearning: false, useContext: false)
                run(fallback) { complete($0, nil) }
            } else {
                complete(info, personalGeneration)
            }
        }
    }

    /// 实时首选改用和松手时一样的完整识别（字相同，更费 CPU）。只给检查和测速对照用。
    public var previewUsesFullSearch = false

    /// 实时首选只要第一名，用 PathDecoder.recognizeTop 省掉不可能赢的搜索，首选和松手时的完整识别相同。
    private func previewRecognition(_ points: [CGPoint], times: [Double], useLearning: Bool) -> () -> SwipeCandidate? {
        guard !previewUsesFullSearch, let decoder = language.recognizer as? PathDecoder else {
            let work = recognitionWork(points, limit: 1, times: times, useLearning: useLearning)
            return { work().first }
        }
        let context = language.kind == .english ? contextWord : nil
        let t = times.count == points.count ? times : nil
        let lexicon = useLearning ? userLexicon : nil
        return { decoder.recognizeTop(points, context: context, times: t, userLexicon: lexicon) }
    }

    /// 滑动途中的实时首选（大屏模式）：返回一个可以在后台线程跑的识别，结果是“如果现在松手会出的首选”
    /// （文字按 Shift 处理过，拼音带汉字提示）。
    public func previewWork(_ points: [CGPoint], times: [Double] = []) -> () -> (text: String, hint: String?)? {
        let english = language.kind == .english
        let usesPersonalData = personalDataGeneration != nil
        previewFocus = (focusGeneration, usesPersonalData)
        let work = previewRecognition(points, times: times, useLearning: usesPersonalData)
        let shift = shift
        return {
            guard let top = work() else { return nil }
            var text = top.text
            if english {
                switch shift {
                case .off: break
                case .locked: text = text.uppercased()
                case .once: text = (text.first.map { $0.uppercased() } ?? "") + text.dropFirst()
                }
            }
            return (text, top.hint)
        }
    }

    /// App 与 previewWork 在同一主线程调用栈中创建交付回调。后台工作结束后在主线程核对焦点。
    public func guardLivePreview(_ done: @escaping ((text: String, hint: String?)?) -> Void)
        -> ((text: String, hint: String?)?) -> Void {
        let focus = previewFocus
        return { [weak self] result in
            guard let self, focus.generation == self.focusGeneration,
                  !focus.usesPersonalData || self.personalDataIsCurrent(focus.generation) else {
                done(nil)
                return
            }
            done(result)
        }
    }

    private func finishSwipe(_ points: [CGPoint], times: [Double], info: [SwipeCandidate],
                             personalGeneration: Int?, allowLearning: Bool) {
        if usingDirectChinese {
            guard !directBlocked() else { breakContext(); return }
            publish(.stroke(points: points, times: times, language: language.label, candidates: info, committed: nil),
                    allowLearning: false)
            guard !info.isEmpty else { return }
            var state = chinese ?? ChineseComposition()
            state.strokes.append(.swipe(points, paths: info))
            updateChinese(state)
            return
        }
        // 拼音不跟 Shift：大写字母会让拼音输入法直接输出英文。
        let english = language.kind == .english
        spaceAfterWord = false
        let found = info.map { english ? applyShift($0.text) : $0.text }
        publish(.stroke(points: points, times: times, language: language.label, candidates: info, committed: found.first),
                allowLearning: allowLearning)
        guard let top = found.first else { return }
        canUndoDelete = false
        canRedoDelete = false
        if language.kind == .english, swipedWord != nil || lastWasWordChar { sink.insert(" ") }
        sink.insert(top)
        if english { consumeShift() }
        candidates = found
        candidateInfo = info
        candidateGeneration = personalGeneration
        selectedCandidate = 0
        predictions = []
        predictionsUseLearning = false
        swipeContext = info.first?.units.last.map { ($0, personalGeneration) }
        swipedWord = top
        lastWasWordChar = true
        onChange?()
    }

    /// 点候选词：把刚滑出来的词换掉。
    public func pickCandidate(_ index: Int) {
        guard !busy else { return }
        if usingDirectChinese {
            if candidates.indices.contains(index) { commitChinese(candidates[index], index: index) }
            return
        }
        if let candidateGeneration, !personalDataIsCurrent(candidateGeneration) {
            invalidateWordLearningContext()
            return
        }
        guard candidates.indices.contains(index), let current = swipedWord, index != selectedCandidate else { return }
        let word = candidates[index]
        let context = candidateInfo[index].units.last.map { ($0, candidateGeneration) }
        publish(.pick(index: index, text: word))
        swipeContext = context
        sink.deleteBackward(current.count)
        sink.insert(word)
        swipedWord = word
        selectedCandidate = index
        onChange?()
    }

    /// 句子还在继续的标点：点了之后照样推荐下一个词。
    static let continuingPunctuation: Set<Character> = [",", ";", ":"]

    /// 按 contextWord 算下一个英文词推荐。大小写跟 Shift。
    private func showPredictions(needSpace: Bool) {
        guard language.kind == .english, let word = contextWord, let decoder = language.recognizer as? PathDecoder else {
            predictions = []
            predictionsUseLearning = false
            return
        }
        let corpus = decoder.nextWords(after: word)
        let words = canLearn ? decoder.nextWords(after: word, userLexicon: userLexicon) : corpus
        predictionsUseLearning = swipeContext?.generation != nil || words != corpus
        predictions = words.map { applyShift($0) }
        predictionsNeedSpace = needSpace
    }

    /// 点下一个词推荐：插入这个词（需要时先补空格），当成刚打完一个词（退格整个删掉、下一笔自动补空格），
    /// 再接着推荐它后面的词。
    public func pickPrediction(_ index: Int) {
        guard !busy, predictions.indices.contains(index) else { return }
        if language.kind == .pinyin {
            if predictionsUseLearning, !canRemember { refreshChinesePredictions(); return }
            commitChinese(predictions[index], index: nil)
            return
        }
        if predictionsUseLearning, !canLearn {
            invalidateWordLearningContext()
            return
        }
        let word = predictions[index]
        let generation = predictionsUseLearning ? focusGeneration : nil
        publish(.predict(word))
        if predictionsNeedSpace { sink.insert(" ") }
        sink.insert(word)
        consumeShift()
        clearSwipe()
        swipedWord = word
        swipeContext = (word.lowercased(), generation)
        lastWasWordChar = true
        showPredictions(needSpace: true)
        onChange?()
    }

    /// 在空格键上左右滑动：移动光标。之后光标不在刚打的词末尾了，不再整词删除，也不自动补空格。
    public func moveCursor(by steps: Int) {
        if deferIfBusy({ [unowned self] in self.moveCursor(by: steps) }) { return }
        guard steps != 0 else { return }
        breakChineseCarry()
        publish(.cursor(steps: steps))
        sink.moveCursor(by: steps)
        clearSwipe()
        lastWasWordChar = false
        onChange?()
    }

    /// 刚用退格滑动删过词，候选栏可以显示“撤销删除”。做了别的操作后清掉。
    public private(set) var canUndoDelete = false
    /// 刚撤销了滑动删词：可以重做（再删一次）。重做后又可以撤销。
    public private(set) var canRedoDelete = false

    /// 正在滑动删词：已经在目标文本框里选中了几个词（实时预览）。
    public private(set) var pendingDeleteCount = 0

    /// 滑动删词过程中，选中的词数变成 count：在目标文本框里扩大或缩小选区，用户能直接看到要删哪些词。
    public func previewDelete(_ count: Int) {
        if deferIfBusy({ [unowned self] in self.previewDelete(count) }) { return }
        let n = max(0, count)
        guard n != pendingDeleteCount else { return }
        if pendingDeleteCount == 0 {
            learningLabeler.handle(.contextBreak)
            breakChineseCarry()
            clearSwipe()
            lastWasWordChar = false
        }
        if n > pendingDeleteCount {
            sink.extendSelectionByWords(n - pendingDeleteCount)
        } else {
            // 缩小：先取消选区回到原光标处，再重新往回选 n 个词。不用 ⌥⇧→ 按词缩：
            // 往回选超过了文本开头时，多按的 ⌥⇧← 没有效果，再按同样次数的 ⌥⇧→ 会缩过头。
            sink.collapseSelection()
            if n > 0 { sink.extendSelectionByWords(n) }
        }
        pendingDeleteCount = n
        onChange?()
    }

    /// 滑动删词松手：选区里有词就删掉（一步操作，可撤销）；滑回 0 就什么都不做。
    /// sameTarget 为 false（App 判断出焦点在滑动途中换了 App）时不删。
    /// selectionEmpty 为 true（App 读到选区是空的，比如文本框本来就是空的）时不删，也不提供“撤销删除”：
    /// 这时撤销（⌘Z）撤的是目标 App 自己的上一步（比如发送消息时清空输入框），会把旧文字恢复回来。
    public func commitDelete(sameTarget: Bool = true, selectionEmpty: Bool = false) {
        if deferIfBusy({ [unowned self] in self.commitDelete(sameTarget: sameTarget, selectionEmpty: selectionEmpty) }) { return }
        let n = pendingDeleteCount
        pendingDeleteCount = 0
        guard n > 0 else { onChange?(); return }
        guard !selectionEmpty else {
            // 选区本来就是空的，不用取消（发 → 键反而会把光标挪一格）。
            clearSwipe(); lastWasWordChar = false; onChange?(); return
        }
        guard sameTarget else {
            // 滑动过程中焦点换到了别的 App：选区在原来的 App 里，删除键会落到新的 App，放弃这次删除。
            clearSwipe(); lastWasWordChar = false; onChange?(); return
        }
        publish(.deleteWords(count: n))
        sink.deleteSelection()
        clearSwipe()
        lastWasWordChar = false
        canUndoDelete = true
        onChange?()
    }

    /// 滑动删词取消（收起键盘时还按着退格）：不删，sameTarget、selectionEmpty 同 commitDelete。
    /// 只有焦点还在开始时的 App、选区不是空的，才取消选区（→ 键）；否则什么都不发：
    /// 焦点换了 App 时 → 键会落到新的 App，选区是空的时 → 键会把光标挪一格。
    public func cancelDelete(sameTarget: Bool = true, selectionEmpty: Bool = false) {
        if deferIfBusy({ [unowned self] in self.cancelDelete(sameTarget: sameTarget, selectionEmpty: selectionEmpty) }) { return }
        let n = pendingDeleteCount
        pendingDeleteCount = 0
        guard n > 0 else { onChange?(); return }
        if sameTarget, !selectionEmpty { sink.collapseSelection() }
        clearSwipe()
        lastWasWordChar = false
        onChange?()
    }

    /// 按住退格往左滑：一次删掉 count 个词（仿 Gboard）。不需要预览时直接用这个。
    public func deleteWords(_ count: Int) {
        if deferIfBusy({ [unowned self] in self.deleteWords(count) }) { return }
        guard count > 0 else { return }
        breakChineseCarry()
        publish(.deleteWords(count: count))
        sink.deleteWords(count)
        clearSwipe()
        lastWasWordChar = false
        canUndoDelete = true
        onChange?()
    }

    /// 撤销刚才的滑动删词。
    public func undoDelete() {
        guard canUndoDelete, !busy else { return }
        publish(.undo)
        sink.undo()
        canUndoDelete = false
        canRedoDelete = true
        onChange?()
    }

    /// 重做刚撤销的滑动删词（⌘⇧Z），之后又可以撤销。
    public func redoDelete() {
        guard canRedoDelete, !busy else { return }
        publish(.redo)
        sink.redo()
        canRedoDelete = false
        canUndoDelete = true
        onChange?()
    }

    /// 用户在键盘外点了鼠标（换了光标位置、点了输入法候选窗等）：之前的上下文不再可靠，
    /// 不再补空格，也不再整词删除或替换刚滑出的词。
    public func breakContext() { breakContext(sameField: false) }

    private func breakContext(sameField: Bool) {
        // 在键盘外点了鼠标：正在识别的那一笔和排队的操作原本是给旧输入框的，丢掉（不打进新的焦点）。
        cancelPending()
        if deferIfBusy({ [unowned self] in self.breakContext(sameField: sameField) }) { return }
        publish(.contextBreak, sameField: sameField)
        guard chinese != nil || swipedWord != nil || lastWasWordChar || !candidates.isEmpty
                || spaceAfterWord || canUndoDelete || canRedoDelete || swipeContext != nil else { return }
        clearSwipe()
        lastWasWordChar = false
        onChange?()
    }

    /// 键盘收起时调用，下次弹出不再接着上次的状态补空格。
    public func reset() {
        if usingDirectChinese { cancelPending() }
        if deferIfBusy({ [unowned self] in self.reset() }) { return }
        publish(.contextBreak)
        clearSwipe()
        pendingDeleteCount = 0
        lastWasWordChar = false
        shift = .off
        layer = .letters
        onChange?()
    }

    /// 放弃正在识别的那一笔和排在后面的操作（焦点换了：在键盘外点了鼠标、测试平台换题或结束）。
    /// 宁可丢掉这一笔，也不把字打进新的输入框。没有在识别时什么都不做。
    public func cancelPending() {
        guard isRecognizing || !deferred.isEmpty else { return }
        recognitionGeneration += 1
        isRecognizing = false
        deferred = []
        drainDeferred()
    }

    /// 暂停执行排队的操作（新的操作也排队），直到 resumeQueue。App 切换系统输入法期间用：
    /// 输入法真正切过去之前发出的按键会按旧的输入法处理。
    public func suspendQueue() { suspendCount += 1 }
    public func resumeQueue() {
        guard suspendCount > 0 else { return }
        suspendCount -= 1
        drainDeferred()
    }

    /// 正在识别（或队列暂停）时把操作排到后面，返回 true；否则返回 false，调用方马上执行。
    private func deferIfBusy(_ f: @escaping () -> Void) -> Bool {
        guard busy else { return false }
        deferred.append(f)
        return true
    }

    /// 没有在识别时马上执行，否则排在识别结果和之前排队的操作之后（App 用它在出字后读系统候选）。
    public func whenIdle(_ f: @escaping () -> Void) {
        if !deferIfBusy(f) { f() }
    }

    private func drainDeferred() {
        while !busy, !deferred.isEmpty { deferred.removeFirst()() }
    }

    private func clearSwipe() {
        if chinese != nil { chinese = nil; chineseRevision &+= 1 }
        predictions = []
        predictionsUseLearning = false
        spaceAfterWord = false
        canUndoDelete = false
        canRedoDelete = false
        swipeContext = nil
        swipedWord = nil
        clearCandidates()
    }

    private func clearCandidates() {
        candidates = []
        candidateInfo = []
        candidateGeneration = nil
        selectedCandidate = nil
    }

    private func applyShift(_ s: String) -> String {
        switch shift {
        case .off: return s
        case .locked: return s.uppercased()
        case .once:
            guard let f = s.first else { return s }
            return f.uppercased() + s.dropFirst()
        }
    }

    private func consumeShift() {
        if shift == .once { shift = .off }
    }
}

/// 什么都不做的输出，采样模式用。
final class NullSink: TextSink {
    static let shared = NullSink()
    func insert(_ text: String) {}
    func deleteBackward(_ count: Int) {}
    func pressReturn() {}
    func moveCursor(by steps: Int) {}
    func deleteWords(_ count: Int) {}
    func collapseSelection() {}
    func extendSelectionByWords(_ delta: Int) {}
    func deleteSelection() {}
    func undo() {}
    func redo() {}
}


// MARK: - Independent Chinese

extension InputController {
    /// A machine with no system Pinyin source can still use the bundled decoder.
    package func setDirectChinese(_ engine: DirectChinese?, fallback: Language? = nil) {
        cancelPending()
        discardChinesePhrase()   // 半句话不当成打完了
        reset()
        directChinese = engine
        if engine != nil, !languages.contains(where: { $0.kind == .pinyin }), let fallback {
            languages.append(fallback)
            addedChinese = true
        } else if engine == nil && addedChinese {
            if language.kind == .pinyin { languageIndex = 0 }
            languages.removeLast()
            addedChinese = false
        }
        chineseRevision &+= 1
        onChange?()
    }

    /// 系统已确认上屏。只记确认的汉字，不能把系统上屏的部分当成可由本键盘整词删除的联想。
    package func showSystemPredictions(_ text: String, using model: ChinesePrediction) {
        guard !busy, language.kind == .pinyin, !usingDirectChinese, !suppressOutput,
              !directBlocked(), candidates.isEmpty, !text.isEmpty else { return }
        systemPrediction = model
        var state = chineseCarry
        chineseCarry = ChineseComposition()
        state.history.append(.init(word: String(text.suffix(64)), strokes: [], page: 0, learn: canRemember, system: true))
        state.trim()
        displayChinese(state)
    }

    package static let chinesePunctuation = ["，", "。", "？", "！", "、", "……"]
    package var hasConfirmedChinese: Bool {
        language.kind == .pinyin && chinese?.strokes.isEmpty == true && chinese?.history.isEmpty == false
    }

    package func pickChinesePunctuation(_ index: Int) {
        guard !busy, !suppressOutput, hasConfirmedChinese, Self.chinesePunctuation.indices.contains(index) else { return }
        if !directBlocked() { sink.insert(Self.chinesePunctuation[index]) }
        finishPhrase()
        breakContext()
    }

    package var allChineseChoices: [String] { chinese?.choices ?? [] }

    // 面板使用全列表序号。退格改选时恢复所选项所在的八字页。
    package func pickChineseChoice(_ index: Int) {
        guard usingDirectChinese, !busy, allChineseChoices.indices.contains(index) else { return }
        chinese?.page = index / Self.chinesePageSize
        commitChinese(allChineseChoices[index], index: index)
    }

    /// 记住的句子变了，或刚确认是普通输入框：按同一段已确认的字重算联想。还有字没选完、结果没变时什么都不动。
    package func refreshChinesePredictions() {
        guard !busy, hasConfirmedChinese, let state = chinese else { return }
        let new = chinesePredictions(state, personal: canRemember)
        predictionsUseLearning = new.personal
        guard new.words != predictions else { return }
        predictions = new.words
        chineseRevision &+= 1
        onChange?()
    }

    /// 已确认的字接下来的联想。personal 为 true 时加上记住的句子，返回值说明有没有加进去。
    private func chinesePredictions(_ state: ChineseComposition, personal: Bool) -> (words: [String], personal: Bool) {
        let context = state.history.map(\.word).joined()
        let words = (directChinese?.prediction ?? systemPrediction)?.predict(String(context.suffix(64))) ?? []
        guard personal, !state.truncated, let memory = chineseMemory else { return (words, false) }
        let merged = memory.merge(context, into: words)
        return (merged, merged != words)
    }

    package func turnChinesePage(_ delta: Int) {
        guard !busy, !directBlocked(), var state = chinese, (0..<chinesePages).contains(state.page + delta) else { return }
        state.page += delta
        displayChinese(state)
    }

    private func updateChinese(_ input: ChineseComposition, page: Int = 0) {
        guard let engine = directChinese else { return }
        var state = input
        state.consumed = state.strokes.count
        repeat {
            state.choices = engine.candidates(Array(state.strokes.prefix(state.consumed)), previous: state.history.last?.word ?? "")
            if !state.choices.isEmpty || state.consumed <= 1 { break }
            state.consumed -= 1
        } while true
        state.page = min(page, max(0, (state.choices.count - 1) / Self.chinesePageSize))
        displayChinese(state)
    }

    private func displayChinese(_ state: ChineseComposition) {
        clearSwipe()
        chinese = state
        chineseRevision &+= 1
        if state.strokes.isEmpty {
            (predictions, predictionsUseLearning) = chinesePredictions(state, personal: canRemember)
        } else {
            candidates = Array(state.choices.dropFirst(state.page * Self.chinesePageSize).prefix(Self.chinesePageSize))
        }
        onChange?()
    }

    private func commitChinese(_ word: String, index: Int?) {
        guard var state = chinese, !directBlocked() else { breakContext(); return }
        state.history.append(.init(word: word, strokes: Array(state.strokes.prefix(state.consumed)), page: state.page, learn: canRemember))
        state.trim()
        state.strokes.removeFirst(state.consumed)
        state.consumed = 0
        state.choices = []
        state.page = 0
        sink.insert(word)
        if state.strokes.isEmpty { displayChinese(state) } else { updateChinese(state) }
        if let index { publish(.pick(index: index, text: word), allowLearning: false) }
        else { publish(.predict(word)) }
    }

    private func handleChineseKey(_ action: KeyAction) -> Bool {
        if directBlocked() {
            let hadSelection = chinese != nil
            if hadSelection { breakContext() }
            return hadSelection && action != .globe
        }
        var state = chinese ?? ChineseComposition()
        let pending = !state.strokes.isEmpty
        switch action {
        case .char(let c) where c.isASCII && c.isLetter:
            if let typed = state.strokes.last?.typed {
                guard typed.count < 48 else { return true }
                state.strokes[state.strokes.count - 1].typed = typed + String(c)
            } else {
                guard !chineseAtLimit else { return true }
                state.strokes.append(ChineseStroke(typed: String(c)))
            }
            updateChinese(state)
        case .backspace where pending:
            var stroke = state.strokes.removeLast()
            if let typed = stroke.typed, typed.count > 1 {
                stroke.typed = String(typed.dropLast())
                state.strokes.append(stroke)
            }
            updateChinese(state)
        case .backspace where !state.history.isEmpty:
            let last = state.history.removeLast()
            sink.deleteBackward(last.word.count)
            state.strokes = last.strokes
            if usingDirectChinese { updateChinese(state, page: last.page) }
            else { displayChinese(state) }
        case .space where pending, .enter where pending:
            pickCandidate(0)
        case .char(let digit) where pending && digit.isNumber:
            if let n = digit.wholeNumberValue, (1...Self.chinesePageSize).contains(n) { pickCandidate(n - 1) }
        case .char where pending:
            guard !candidates.isEmpty else { return true }
            pickCandidate(0)
            return false
        default:
            return false
        }
        return true
    }
}
