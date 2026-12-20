import AppKit
import SwipeCore

// MARK: - 题目

struct TestPrompt {
    /// 要打出的文字（中文题是汉字）。
    let text: String
    /// 中文题的拼音，按词用空格隔开；采样时用它判断识别对不对。
    let pinyin: String?

    /// 采样时期望识别器输出的文字：英文就是题目，中文是去掉空格的拼音。
    var expectedStroke: String { pinyin.map { $0.replacingOccurrences(of: " ", with: "") } ?? text }
}

struct TestSet {
    /// calibration：每条一笔；typing：打完按回车；drill：金山打字式练习，打对自动换下一条。
    enum Mode: String { case calibration, typing, drill }
    let name: String
    let mode: Mode
    /// "EN" 或 "中"
    let language: String
    let prompts: [TestPrompt]
    /// 练习题的划分：dev 可以拿来调参，test 只在定方案后做对比。
    var split: String? = nil
    /// 练习题从这一条起是一段（每条一句），之前是短语。
    var paragraphStart: Int? = nil

    /// 界面上显示的名字（name 会写进记录文件，保持中文不变，方便和旧记录对照）。
    var displayName: String {
        let en = ["英文采样（每条一笔）": "English samples (one swipe each)", "中文采样（每条一笔）": "Chinese samples (one swipe each)",
                  "英文打字测试": "English typing test", "中文打字测试": "Chinese typing test"]
        if mode == .drill {
            let round = name.replacingOccurrences(of: "中文打字 ", with: "")
            return tr(name, "Chinese drill " + round.replacingOccurrences(of: "练习", with: "practice ").replacingOccurrences(of: "测验", with: "test "))
        }
        return tr(name, en[name] ?? name)
    }

    static func en(_ words: [String]) -> [TestPrompt] { words.map { TestPrompt(text: $0, pinyin: nil) } }
    static func zh(_ pairs: [(String, String)]) -> [TestPrompt] { pairs.map { TestPrompt(text: $0.0, pinyin: $0.1) } }

    static let all: [TestSet] = [
        TestSet(name: "英文采样（每条一笔）", mode: .calibration, language: "EN", prompts: en([
            "the", "you", "what", "hello", "weather", "movie", "search", "music", "video", "news",
            "google", "play", "next", "season", "episode", "settings", "password", "friends", "world", "good",
            "what is", "how are you", "thank you", "good night", "see you",
        ])),
        TestSet(name: "中文采样（每条一笔）", mode: .calibration, language: "中", prompts: zh([
            ("我", "wo"), ("的", "de"), ("我们", "women"), ("我的", "wo de"), ("你好", "nihao"),
            ("现在", "xianzai"), ("电影", "dianying"), ("今天", "jintian"), ("明天", "mingtian"), ("什么", "shenme"),
            ("怎么", "zenme"), ("谢谢", "xiexie"), ("朋友", "pengyou"), ("音乐", "yinyue"), ("视频", "shipin"),
            ("搜索", "sousuo"), ("电视剧", "dianshiju"), ("综艺", "zongyi"), ("好的", "hao de"), ("我们的", "women de"),
        ])),
        TestSet(name: "英文打字测试", mode: .typing, language: "EN", prompts: en([
            "what is the weather today", "play the next episode", "search for new movies", "thank you very much",
            "how are you doing", "good night and see you tomorrow", "turn on the music", "find the best pizza near me",
        ])),
        TestSet(name: "中文打字测试", mode: .typing, language: "中", prompts: zh([
            ("我想看电影", "wo xiang kan dianying"), ("今天天气怎么样", "jintian tianqi zenmeyang"),
            ("播放下一集", "bofang xia yi ji"), ("我们明天见", "women mingtian jian"),
            ("帮我搜索音乐", "bang wo sousuo yinyue"), ("这个视频很好看", "zhege shipin hen haokan"),
            ("谢谢你的帮助", "xiexie ni de bangzhu"), ("周末去看综艺节目", "zhoumo qu kan zongyi jiemu"),
        ])),
    ] + drillZh
}

/// 测试时用的输入设备，由用户在测试平台里选，写进记录。
enum BenchDevice: String, CaseIterable {
    case trackpad, mouse
    var title: String {
        switch self {
        case .trackpad: return tr("触控板", "Trackpad")
        case .mouse: return tr("鼠标", "Mouse")
        }
    }
    static let defaultsKey = "benchInputDevice"
}

// MARK: - 记录

/// 把一次测试的全部事件按行写成 JSON（JSONL），存在本机：
/// ~/Library/Application Support/SwipeBoard/sessions/
final class SessionRecorder {
    let url: URL
    private let handle: FileHandle
    private let start = Date()

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeBoard/sessions", isDirectory: true)
    }

    init(set: TestSet, panelSize: CGSize, extra: [String: Any] = [:]) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        url = Self.directory.appendingPathComponent("\(f.string(from: Date()))-\(set.mode.rawValue).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        var header: [String: Any] = ["type": "session", "set": set.name, "mode": set.mode.rawValue, "language": set.language,
                                     "panel": ["w": panelSize.width, "h": panelSize.height],
                                     "version": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"]
        header.merge(extra) { _, new in new }
        write(header)
    }

    func write(_ fields: [String: Any]) {
        var f = fields
        f["t"] = (Date().timeIntervalSince(start) * 1000).rounded()
        guard let data = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys]) else { return }
        handle.write(data)
        handle.write("\n".data(using: .utf8)!)
    }

    func record(_ e: InputEvent, label: String?) {
        switch e {
        case let .stroke(points, times, language, candidates, committed):
            var pts: [[Double]] = []
            for (i, p) in points.enumerated() {
                pts.append([round3(p.x), round3(p.y), i < times.count ? times[i].rounded() : 0])
            }
            var f: [String: Any] = [
                "type": "stroke", "language": language, "points": pts,
                "candidates": candidates.map { ["text": $0.text, "units": $0.units, "score": round3($0.score)] },
            ]
            if let committed { f["committed"] = committed }
            if let label { f["label"] = label }
            write(f)
        case let .tap(key, point, language):
            var f: [String: Any] = ["type": "tap", "key": key, "language": language]
            if let p = point { f["x"] = round3(p.x); f["y"] = round3(p.y) }
            write(f)
        case let .pick(index, text):
            write(["type": "pick", "index": index, "text": text])
        case let .language(l):
            write(["type": "language", "language": l])
        case let .cursor(steps):
            write(["type": "cursor", "steps": steps])
        case let .deleteWords(count):
            write(["type": "deleteWords", "count": count])
        case .undo:
            write(["type": "undo"])
        case .redo:
            write(["type": "redo"])
        case let .predict(text):
            write(["type": "predict", "text": text])
        case .contextBreak:
            write(["type": "contextBreak"])
        }
    }

    func close() { try? handle.close() }

    private func round3(_ v: CGFloat) -> Double { (Double(v) * 1000).rounded() / 1000 }
    private func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
}

// MARK: - 窗口

/// 测试平台：采样模式记录“题目 + 一笔轨迹”，打字测试记录完整的输入过程并算速度和准确率。
final class TestBenchWindow: NSObject, NSTextViewDelegate, NSWindowDelegate {
    private let controller: InputController
    private let showKeyboard: () -> Void
    private let panelSize: () -> CGSize

    private var window: NSWindow!
    private let setPicker = NSPopUpButton()
    private let devicePicker = NSPopUpButton()
    private let startButton = NSButton(title: tr("开始", "Start"), target: nil, action: nil)
    private let skipButton = NSButton(title: tr("跳过", "Skip"), target: nil, action: nil)
    private let stopButton = NSButton(title: tr("结束并保存", "Finish and Save"), target: nil, action: nil)
    private let promptLabel = NSTextField(labelWithString: tr("选择一组题目，点“开始”", "Pick a test set and click “Start”"))
    private let pinyinLabel = NSTextField(labelWithString: "")
    /// 练习模式的题目：打过的字标绿或标红，当前要打的字加底色；段落一次显示全部句子。
    private let drillLabel = NSTextField(wrappingLabelWithString: "")
    private let resultLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let textView = BenchTextView()
    private var scroll: NSScrollView!

    private var set: TestSet?
    var isRunning: Bool { recorder != nil }
    private var zhPath = "system-pinyin"
    private var index = 0
    private var recorder: SessionRecorder?
    private var promptShownAt = Date()
    private var firstInputAt: Date?
    // 统计
    private var strokeTop1 = 0, strokeTop3 = 0, strokeCount = 0
    private var typedChars = 0, typedSeconds = 0.0, typedErrors = 0, skipped = 0
    private var advancing = false
    /// 上一次写进记录的输入框内容（已上屏的字、还在拼的拼音），没变就不重复写。
    private var lastText: (committed: String, marked: String)?
    /// 练习时每半秒刷新一次实时速度。
    private var liveTimer: Timer?

    init(controller: InputController, showKeyboard: @escaping () -> Void, panelSize: @escaping () -> CGSize) {
        self.controller = controller
        self.showKeyboard = showKeyboard
        self.panelSize = panelSize
        super.init()
        buildWindow()
    }

    func open() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 440),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = tr("SwipeBoard 测试平台", "SwipeBoard Test Bench")
        window.isReleasedWhenClosed = false
        window.delegate = self
        if let vf = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: vf.midX - 480, y: vf.maxY - 20))
        }

        setPicker.addItems(withTitles: TestSet.all.map(\.displayName))
        devicePicker.autoenablesItems = false
        devicePicker.addItem(withTitle: tr("输入设备…", "Input device…"))
        devicePicker.item(at: 0)?.isEnabled = false
        devicePicker.addItems(withTitles: BenchDevice.allCases.map(\.title))
        let savedDevice = UserDefaults.standard.string(forKey: BenchDevice.defaultsKey)
        devicePicker.selectItem(at: (BenchDevice.allCases.firstIndex { $0.rawValue == savedDevice } ?? -1) + 1)
        devicePicker.target = self
        devicePicker.action = #selector(deviceChanged)
        for (b, sel) in [(startButton, #selector(startTapped)), (skipButton, #selector(skipTapped)), (stopButton, #selector(stopTapped))] {
            b.target = self
            b.action = sel
            b.bezelStyle = .rounded
        }
        skipButton.isEnabled = false
        stopButton.isEnabled = false

        promptLabel.font = .systemFont(ofSize: 44, weight: .semibold)
        promptLabel.alignment = .center
        drillLabel.alignment = .center
        drillLabel.isHidden = true
        pinyinLabel.font = .systemFont(ofSize: 22)
        pinyinLabel.textColor = .secondaryLabelColor
        pinyinLabel.alignment = .center
        resultLabel.font = .systemFont(ofSize: 22)
        resultLabel.alignment = .center
        statusLabel.font = .systemFont(ofSize: 15)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center

        textView.font = .systemFont(ofSize: 30)
        textView.isRichText = false
        textView.delegate = self
        textView.onMarkedTextChange = { [weak self] in self?.inputChanged() }
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true

        let toolbar = NSStackView(views: [setPicker, devicePicker, startButton, skipButton, stopButton])
        toolbar.spacing = 12
        let stack = NSStackView(views: [toolbar, promptLabel, drillLabel, pinyinLabel, scroll, resultLabel, statusLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 24, bottom: 16, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = NSView()
        window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: window.contentView!.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
            scroll.heightAnchor.constraint(equalToConstant: 90),
            resultLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
            drillLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
        ])
        scroll.isHidden = true
    }

    // MARK: 流程

    @objc private func startTapped() {
        stop(save: true)
        let s = TestSet.all[setPicker.indexOfSelectedItem]
        guard let device = selectedDevice else {
            resultLabel.stringValue = tr("先选这次用的输入设备：触控板还是鼠标", "Pick the input device first: trackpad or mouse")
            return
        }
        var extra: [String: Any] = ["device": device.rawValue]
        zhPath = controller.directChinese != nil && s.mode != .calibration ? "direct-chinese" : "system-pinyin"
        if s.language == "中" { extra["zhPath"] = zhPath }
        if s.mode == .drill {
            extra["split"] = s.split ?? NSNull()
            extra["corpus"] = TestSet.drillCorpusVersion
        }
        do {
            recorder = try SessionRecorder(set: s, panelSize: panelSize(), extra: extra)
        } catch {
            resultLabel.stringValue = tr("无法创建记录文件：", "Couldn't create the recording file: ") + error.localizedDescription
            return
        }
        set = s
        index = 0
        strokeTop1 = 0; strokeTop3 = 0; strokeCount = 0
        typedChars = 0; typedSeconds = 0; typedErrors = 0; skipped = 0
        if let li = controller.languages.firstIndex(where: { $0.label == s.language }) {
            controller.selectLanguage(li)
        } else {
            resultLabel.stringValue = tr("没有“\(s.language)”语言（中文需要启用系统“拼音 - 简体”）",
                                         "Language “\(s.language)” isn't available (Chinese needs the system “Pinyin – Simplified” input source)")
            stop(save: false)
            return
        }
        controller.suppressOutput = s.mode == .calibration
        // 测试期间接管输入事件（日常记录暂停），结束时还给原来的处理。
        savedOnEvent = controller.onEvent
        controller.onEvent = { [weak self] e in self?.handle(e) }
        // 测试期间不学用词也不用学到的词（题目里的词会被学进去，测出来的准确率也不再是识别器本身的）。
        savedLearningCheck = controller.wordLearningIsSecure
        controller.wordLearningIsSecure = { true }
        hooked = true
        scroll.isHidden = s.mode == .calibration
        skipButton.isEnabled = true
        stopButton.isEnabled = true
        setPicker.isEnabled = false
        devicePicker.isEnabled = false
        if s.mode == .drill {
            liveTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.updateStatus() }
        }
        showKeyboard()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        resultLabel.stringValue = ""
        showPrompt()
    }

    @objc private func skipTapped() {
        // 上一笔还在识别：结果会记到下一题头上，丢掉。
        controller.cancelPending()
        recorder?.write(["type": "skip", "index": index])
        skipped += 1
        next()
    }

    @objc private func stopTapped() { stop(save: true) }

    @objc private func deviceChanged() {
        if let d = selectedDevice { UserDefaults.standard.set(d.rawValue, forKey: BenchDevice.defaultsKey) }
    }

    private var selectedDevice: BenchDevice? {
        let i = devicePicker.indexOfSelectedItem - 1
        return BenchDevice.allCases.indices.contains(i) ? BenchDevice.allCases[i] : nil
    }

    private func showPrompt() {
        guard let s = set, index < s.prompts.count else { finish(); return }
        if controller.usingDirectChinese { controller.breakContext() }
        let p = s.prompts[index]
        promptLabel.stringValue = p.text
        let oneSwipe = tr("一笔滑完", "in one swipe"), pressReturn = tr("打完按回车", "press Return when done")
        pinyinLabel.stringValue = p.pinyin ?? (s.mode == .calibration ? oneSwipe : pressReturn)
        if s.mode == .calibration, p.pinyin != nil { pinyinLabel.stringValue = (p.pinyin ?? "") + "  ·  " + oneSwipe }
        if s.mode == .typing { pinyinLabel.stringValue = (p.pinyin.map { $0 + "  ·  " } ?? "") + pressReturn }
        if s.mode == .drill { pinyinLabel.stringValue = p.pinyin ?? "" }
        promptLabel.isHidden = s.mode == .drill
        drillLabel.isHidden = s.mode != .drill
        // 练习时保留上一条的结果，自动换题后还能看到刚才那条对没对。
        if s.mode != .drill { resultLabel.stringValue = "" }
        textView.inputContext?.discardMarkedText()
        textView.string = ""
        lastText = nil
        if s.mode != .calibration { window.makeFirstResponder(textView) }
        if s.mode == .drill { renderDrill(committed: "") }
        promptShownAt = Date()
        firstInputAt = nil
        advancing = false
        recorder?.write(["type": "prompt", "index": index, "text": p.text, "pinyin": p.pinyin ?? NSNull(),
                         "expected": p.expectedStroke])
        updateStatus()
    }

    private func handle(_ e: InputEvent) {
        guard let s = set, index < s.prompts.count else { return }
        if firstInputAt == nil { firstInputAt = Date() }
        let prompt = s.prompts[index]
        let label: String? = s.mode == .calibration ? prompt.expectedStroke : nil
        recorder?.record(e, label: label)

        guard s.mode == .calibration, case let .stroke(_, _, _, candidates, _) = e, !advancing else { return }
        let texts = candidates.map(\.text)
        strokeCount += 1
        let ok1 = texts.first == prompt.expectedStroke
        let ok3 = texts.contains(prompt.expectedStroke)
        if ok1 { strokeTop1 += 1 }
        if ok3 { strokeTop3 += 1 }
        let shown = candidates.map { c in c.hint.map { "\(c.units.joined(separator: " "))(\($0))" } ?? c.text }
        resultLabel.stringValue = (ok1 ? "✓ " : ok3 ? tr("△ 在候选里 ", "△ in candidates ") : "✗ ") + tr("识别为：", "Recognized: ") + shown.joined(separator: "  /  ")
        updateStatus()
        advancing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.next() }
    }

    private func next() {
        index += 1
        showPrompt()
    }

    /// auto：练习时打对了自动提交（不用按回车）。
    private func submit(auto: Bool = false) {
        guard let s = set, s.mode == .typing || s.mode == .drill, index < s.prompts.count, !advancing else { return }
        let target = s.prompts[index].text
        let typed = (s.mode == .drill ? currentText().committed : textView.string).trimmingCharacters(in: .whitespacesAndNewlines)
        let start = firstInputAt ?? promptShownAt
        let seconds = max(Date().timeIntervalSince(start), 0.1)
        let dist = editDistance(Array(typed.lowercased()), Array(target.lowercased()))
        typedChars += target.count
        typedSeconds += seconds
        typedErrors += dist
        var row: [String: Any] = ["type": "submit", "index": index, "target": target, "typed": typed,
                                  "seconds": (seconds * 10).rounded() / 10, "editDistance": dist]
        if s.mode == .drill { row["auto"] = auto }
        recorder?.write(row)
        resultLabel.stringValue = String(format: tr("%@  用时 %.1f 秒，错 %d 处", "%@  %.1f s, %d errors"), dist == 0 ? "✓" : "✗", seconds, dist)
        next()
    }

    private func finish() {
        promptLabel.stringValue = tr("完成", "Done")
        promptLabel.isHidden = false
        drillLabel.isHidden = true
        pinyinLabel.stringValue = ""
        let path = recorder?.url.path ?? ""
        let history = set?.mode == .drill ? appendHistory(file: path) : ""
        stop(save: true)
        resultLabel.stringValue = summary() + history + tr("\n记录已保存：", "\nSaved to: ") + path
    }

    /// 练习历史：每轮做完追加一行，和打字记录分开放（`--replay` 读 sessions 文件夹，不能混进去）。
    static var historyURL: URL {
        SessionRecorder.directory.deletingLastPathComponent().appendingPathComponent("typing-history.jsonl")
    }

    /// 记下这一轮的成绩，返回同一轮、同一设备最近几次的速度。
    private func appendHistory(file: String) -> String {
        guard let s = set, typedSeconds > 0, let device = selectedDevice else { return "" }
        let speed = Double(typedChars) / typedSeconds * 60
        let acc = typedChars > 0 ? max(0, 1 - Double(typedErrors) / Double(typedChars)) : 0
        let row: [String: Any] = [
            "date": ISO8601DateFormatter().string(from: Date()), "set": s.name, "split": s.split ?? NSNull(),
            "device": device.rawValue, "zhPath": zhPath, "corpus": TestSet.drillCorpusVersion,
            "chars": typedChars, "seconds": (typedSeconds * 10).rounded() / 10, "errors": typedErrors,
            "skipped": skipped, "speed": (speed * 10).rounded() / 10, "accuracy": (acc * 1000).rounded() / 1000,
            "file": (file as NSString).lastPathComponent,
        ]
        let url = Self.historyURL
        if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data + Data("\n".utf8))
                try? h.close()
            }
        }
        let past = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter { $0["set"] as? String == s.name && $0["device"] as? String == device.rawValue
            && ($0["zhPath"] as? String ?? "system-pinyin") == zhPath }
        let speeds = past.suffix(5).compactMap { $0["speed"] as? Double }.map { String(format: "%.1f", $0) }
        guard speeds.count > 1 else { return "" }
        return tr("\n这一轮用\(device.title)最近 \(speeds.count) 次：", "\nLast \(speeds.count) runs of this round on \(device.title): ")
            + speeds.joined(separator: " → ") + tr(" 字/分钟", " chars/min")
    }

    private var savedOnEvent: ((InputEvent) -> Void)?
    private var savedLearningCheck: (() -> Bool?)?
    /// 已经接管了输入事件和学习开关（stop 时要还原）。
    private var hooked = false

    private func stop(save: Bool) {
        guard let r = recorder else { return }
        // 还在识别的那一笔：恢复真实输出前丢掉，免得采样的笔画打进别的 App。
        controller.cancelPending()
        r.write(["type": "end", "summary": summary()])
        r.close()
        recorder = nil
        // 只还原自己接管过的（开始时语言不可用，还没接管就结束的，不能把 nil 写回去）。
        if hooked {
            controller.onEvent = savedOnEvent
            controller.wordLearningIsSecure = savedLearningCheck
            hooked = false
        }
        savedOnEvent = nil
        savedLearningCheck = nil
        controller.suppressOutput = false
        liveTimer?.invalidate()
        liveTimer = nil
        skipButton.isEnabled = false
        stopButton.isEnabled = false
        setPicker.isEnabled = true
        devicePicker.isEnabled = true
        if set != nil, index < (set?.prompts.count ?? 0) {
            resultLabel.stringValue = tr("已结束。", "Finished. ") + summary() + tr("\n记录已保存：", "\nSaved to: ") + r.url.path
        }
    }

    private func summary() -> String {
        guard let s = set else { return "" }
        switch s.mode {
        case .calibration:
            guard strokeCount > 0 else { return tr("还没有滑动", "No swipes yet") }
            return tr("共 \(strokeCount) 笔：首选正确 \(strokeTop1)，在前 3 个候选里 \(strokeTop3)",
                      "\(strokeCount) swipes: \(strokeTop1) correct first choice, \(strokeTop3) in the top 3")
        case .typing, .drill:
            // 练习时把正在打的这条也算进去，速度实时变化。
            var chars = typedChars, seconds = typedSeconds
            if s.mode == .drill, recorder != nil, !advancing, index < s.prompts.count, let first = firstInputAt {
                let target = Array(s.prompts[index].text), typed = Array(currentText().committed)
                chars += zip(target, typed).prefix { $0 == $1 }.count
                seconds += Date().timeIntervalSince(first)
            }
            guard seconds > 0 else { return tr("还没有提交", "Nothing submitted yet") }
            let perMin = Double(chars) / seconds * 60
            let speed = s.language == "EN" ? String(format: tr("%.1f 词/分钟", "%.1f WPM"), perMin / 5)
                                           : String(format: tr("%.1f 字/分钟", "%.1f characters/min"), perMin)
            let acc = typedChars > 0 ? max(0, 1 - Double(typedErrors) / Double(typedChars)) : 0
            return tr("速度 \(speed)，准确率 \(String(format: "%.0f%%", acc * 100))", "Speed \(speed), accuracy \(String(format: "%.0f%%", acc * 100))")
        }
    }

    private func updateStatus() {
        guard let s = set else { return }
        statusLabel.stringValue = tr("第 \(min(index + 1, s.prompts.count))/\(s.prompts.count) 条", "\(min(index + 1, s.prompts.count)) of \(s.prompts.count)") + "  ·  " + summary()
    }

    // MARK: 自检

    /// `--bench-selftest`：用合成轨迹走一遍采样和打字测试，验证记录流程（不需要真人操作）。
    /// swipe 通过真实的键盘视图注入一笔；打字测试会真的往本窗口的输入框发按键。
    func runSelfTest(swipe: @escaping ([CGPoint]) -> Void, done: @escaping ([String]) -> Void) {
        var steps: [(Double, () -> Void)] = []
        var paths: [String] = []
        var rng = SeededRandom(seed: 1)
        func at(_ delay: Double, _ f: @escaping () -> Void) { steps.append((delay, f)) }
        func start(_ i: Int) {
            at(0.5) {
                // 自检记录放在 selftest 子文件夹，设备随便选一个（不改用户保存的选择）。
                if self.selectedDevice == nil { self.devicePicker.selectItem(at: 1) }
                self.setPicker.selectItem(at: i)
                self.startTapped()
            }
        }
        func stroke(for text: String) -> [CGPoint] {
            SwipeSynth.path(for: text.replacingOccurrences(of: " ", with: ""), noise: 0.12, rng: &rng)
        }
        func save() { at(0.5) { if let u = self.recorder?.url.path { paths.append(u) }; self.stop(save: true) } }

        // 英文采样：前 3 题。
        start(0)
        for k in 0..<3 { at(1.3) { swipe(stroke(for: TestSet.all[0].prompts[k].expectedStroke)) } }
        save()
        // 英文打字测试：第 1 句逐词滑动，回车提交。
        start(2)
        for w in TestSet.all[2].prompts[0].text.split(separator: " ") { at(0.6) { swipe(stroke(for: String(w))) } }
        at(0.8) { self.controller.tap(KeyboardLayout.keys(for: .letters).first { $0.action == .enter }!) }
        save()
        // 中文采样：前 4 题（含 “我的” wo de）。
        if controller.languages.count > 1 {
            start(1)
            for k in 0..<4 { at(1.3) { swipe(stroke(for: TestSet.all[1].prompts[k].expectedStroke)) } }
            save()
            // 中文练习：第 1 题逐词滑动，记录里应有系统拼音拼写中的输入框内容（text 行的 marked）。
            let drill = TestSet.all.firstIndex { $0.mode == .drill }!
            start(drill)
            for w in (TestSet.all[drill].prompts[0].pinyin ?? "").split(separator: " ") { at(1.0) { swipe(stroke(for: String(w))) } }
            // 空格选系统首选：首选是整句时打对，应自动提交（submit 行 auto 为 true）并换到第 2 题。
            at(1.0) { self.controller.tap(KeyboardLayout.keys(for: .letters).first { $0.action == .space }!) }
            at(1.0) {}
            save()
        }
        at(0.5) { done(paths) }

        func run(_ i: Int) {
            guard i < steps.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + steps[i].0) {
                steps[i].1()
                run(i + 1)
            }
        }
        run(0)
    }

    // 回车 = 提交（打字测试）。
    func textView(_ textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)), set?.mode == .typing || set?.mode == .drill {
            submit()
            return true
        }
        return false
    }

    func windowWillClose(_ notification: Notification) { stop(save: true) }

    // MARK: 练习

    /// 输入框内容分成已上屏的字和系统拼音还在拼的部分（marked text）。只看本窗口自己的输入框。
    private func currentText() -> (committed: String, marked: String) {
        let str = textView.string as NSString
        let r = textView.markedRange()
        guard r.location != NSNotFound, r.length > 0, NSMaxRange(r) <= str.length else { return (str as String, "") }
        return (str.replacingCharacters(in: r, with: ""), str.substring(with: r))
    }

    func textDidChange(_ notification: Notification) { inputChanged() }

    private func inputChanged() {
        guard let s = set, s.mode != .calibration, recorder != nil, index < s.prompts.count, !advancing else { return }
        let now = currentText()
        if lastText?.committed != now.committed || lastText?.marked != now.marked {
            lastText = now
            // 离线标注每一笔要看拼音拼到哪里、上屏了什么（scripts/typing-report.py）。
            recorder?.write(["type": "text", "index": index, "committed": now.committed, "marked": now.marked])
        }
        guard s.mode == .drill else { return }
        if firstInputAt == nil, !(now.committed.isEmpty && now.marked.isEmpty) { firstInputAt = Date() }
        renderDrill(committed: now.committed)
        updateStatus()
        let done = now.marked.isEmpty && now.committed.trimmingCharacters(in: .whitespacesAndNewlines) == s.prompts[index].text
        if done { submit(auto: true) }
    }

    private func renderDrill(committed: String) {
        guard let s = set, index < s.prompts.count else { return }
        let big = NSFont.systemFont(ofSize: 44, weight: .semibold), small = NSFont.systemFont(ofSize: 30)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineSpacing = 6
        let out = NSMutableAttributedString()
        func add(_ text: String, _ color: NSColor, _ font: NSFont, _ extra: [NSAttributedString.Key: Any] = [:]) {
            var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
            a.merge(extra) { _, new in new }
            out.append(NSAttributedString(string: text, attributes: a))
        }
        let start = s.paragraphStart ?? s.prompts.count
        let lines = index >= start ? Array(start..<s.prompts.count) : [index]
        for (k, i) in lines.enumerated() {
            if k > 0 { add("\n", .labelColor, small) }
            let text = Array(s.prompts[i].text)
            if i != index {
                add(String(text), i < index ? .tertiaryLabelColor : .secondaryLabelColor, small)
                continue
            }
            let typed = Array(committed)
            for (j, ch) in text.enumerated() {
                if j < typed.count {
                    let ok = typed[j] == ch
                    add(String(ch), ok ? .systemGreen : .systemRed, big, ok ? [:] : [.underlineStyle: NSUnderlineStyle.single.rawValue])
                } else {
                    add(String(ch), .labelColor, big, j == typed.count ? [.backgroundColor: NSColor.selectedTextBackgroundColor] : [:])
                }
            }
            if typed.count > text.count { add("  +\(typed.count - text.count)", .systemRed, small) }
        }
        drillLabel.attributedStringValue = out
    }

    private func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}

/// 测试平台的输入框。系统拼音拼写中的内容（marked text）变化时 NSTextView 不发 textDidChange，
/// 这里补一个回调，练习模式才能记下每一笔拼到哪里。
final class BenchTextView: NSTextView {
    var onMarkedTextChange: (() -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onMarkedTextChange?()
    }

    override func unmarkText() {
        super.unmarkText()
        onMarkedTextChange?()
    }
}
