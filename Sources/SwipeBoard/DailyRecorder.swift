import AppKit
import ApplicationServices
import Carbon
import SwipeCore

/// 日常使用时记录滑动，用来扩充评测和调参数据。菜单里打开，默认关；只存在本机。
///
/// 答案由 ImplicitLabeler 从操作推断（点了候选、没改、退格后重滑或手打）。脱敏规则：
/// - 只记滑动的笔画（轨迹、每点时间、候选、推断的答案和来源），点击的键一律不记。
/// - 焦点在密码框时整笔不记（系统“安全输入”开着，或焦点元素是密码框）；判断不出来也不记。
/// - 答案的每个词（拼音的每个单元）都要在词表前 2 万，否则整笔不记（避免人名之类）。
/// - 不记上一个词、App、窗口、前后文字和具体时刻；文件按日期分，每次写入时打乱整份文件的顺序。
final class DailyRecorder {
    static let enabledKey = "dailyRecording"
    static let topWords = 20000

    static var directory: URL {
        // 调试（--probe-daily）：环境变量 SWIPEBOARD_DAILY_DIR 换一个文件夹，不碰真正的记录。
        if let d = ProcessInfo.processInfo.environment["SWIPEBOARD_DAILY_DIR"] { return URL(fileURLWithPath: d, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeBoard/daily", isDirectory: true)
    }

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            if newValue { loadAllowed() } else { flush() }
        }
    }

    private let labeler = ImplicitLabeler()
    /// 允许记录的词（拼音是单元）是词表前 topWords 个。App 启动时接上已经建好的解码器，直接按词的编号判断，
    /// 不再另读两份词表、建两个 2 万词的 Set（2026-12-12）。
    private var decoders: [String: PathDecoder] = [:]
    /// 没接上解码器时的后备：后台读词表，没读完之前的笔不记（否则密码框检查会排在读词表后面，等它执行时焦点可能已经换了，审核 2026-11-28）。
    /// 读两份词表要 100 多毫秒，放在主线程第一次保存时加载会让那一下点击卡住（2026-11-28 在 120 Hz 屏上测出 120–140 ms）。
    private var allowed: [String: Set<String>]?
    private var loadingAllowed = false

    func attachDecoders(_ languages: [Language]) {
        for l in languages {
            if let d = l.recognizer as? PathDecoder { decoders[l.label] = d }
        }
    }

    private func loadAllowed() {
        guard decoders.isEmpty, allowed == nil, !loadingAllowed else { return }
        loadingAllowed = true
        queue.async { [weak self] in
            var out: [String: Set<String>] = [:]
            for (lang, name) in [("EN", "words-en"), ("中", "pinyin-zh")] {
                guard let d = try? Lexicon.loadDecoder(named: name) else { continue }
                out[lang] = Set((0..<min(Self.topWords, d.unitCount)).map { d.unit(at: $0).text })
            }
            DispatchQueue.main.async { self?.allowed = out; self?.loadingAllowed = false }
        }
    }
    /// 每一笔滑动时焦点是不是密码框（按 ImplicitLabeler 的编号）。没有记录表示还没判断出来。
    private var secure: [Int: Bool] = [:]
    private var buffer: [String] = []
    private let queue = DispatchQueue(label: "SwipeBoard.DailyRecorder")

    init() {
        labeler.onLabeled = { [weak self] in self?.store($0) }
    }

    func handle(_ e: InputEvent) {
        guard enabled else { return }
        if decoders.isEmpty, allowed == nil { loadAllowed(); labeler.handle(.contextBreak); return }
        if case let .stroke(_, _, _, _, committed) = e, committed != nil { checkSecure(id: labeler.upcomingID) }
        labeler.handle(e)
    }

    /// 写盘（收起键盘、关掉记录时调用；退出时 wait 为 true，写完再返回）。
    func flush(wait: Bool = false) {
        guard !buffer.isEmpty else { return }
        let lines = buffer
        buffer = []
        let day = Self.dayString()
        if wait { queue.sync { Self.append(lines, day: day) } } else { queue.async { Self.append(lines, day: day) } }
    }

    // MARK: - 密码框

    private func checkSecure(id: Int) {
        if IsSecureEventInputEnabled() { secure[id] = true; return }
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { secure[id] = true; return }
        queue.async { [weak self] in
            let isSecure = Self.focusedIsSecure(pid: pid, site: "secure.daily")
            DispatchQueue.main.async { self?.secure[id] = isSecure }
        }
    }

    /// 焦点元素是不是密码框。读不到时当成是（宁可少记）。
    static func focusedIsSecure(pid: pid_t, site: String) -> Bool {
        nonSecureFocus(pid: pid, site: site) == nil
    }

    static func nonSecureFocus(pid: pid_t, site: String) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var focused: CFTypeRef?
        AXCount.call(site, kAXFocusedUIElementAttribute)
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused else { return nil }
        let el = focused as! AXUIElement
        var sub: CFTypeRef?
        AXCount.call(site, kAXSubroleAttribute)
        let err = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &sub)
        // 没有子角色（普通文本框常见）是正常的；其他错误（超时、App 没响应）判断不出来，当成是。
        if err == .noValue || err == .attributeUnsupported { return el }
        guard err == .success else { return nil }
        return (sub as? String) == kAXSecureTextFieldSubrole ? nil : el
    }

    // MARK: - 过滤和保存

    private func store(_ s: ImplicitLabeler.Labeled) {
        defer { secure[s.id] = nil }
        guard secure[s.id] == false else { return }
        let checkWord: (String) -> Bool
        if let d = decoders[s.language] {
            checkWord = { d.isTopWord($0, limit: Self.topWords) }
        } else if let words = allowed?[s.language] {
            checkWord = { words.contains($0) }
        } else {
            loadAllowed(); return
        }
        let label = s.label.lowercased()
        let units = s.units?.map { $0.lowercased() }
            ?? (s.language == "EN" ? label.split(separator: " ").map(String.init) : Self.segment(label, checkWord))
        guard let units, !units.isEmpty, units.allSatisfy(checkWord) else { return }
        func r(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
        let obj: [String: Any] = [
            "type": "stroke",
            "language": s.language,
            "label": label,
            "labelSource": s.source.rawValue,
            // 没有时间（或个数对不上）时补 0，不能让 zip 把轨迹截短。
            "points": s.points.enumerated().map { i, p in
                [r(Double(p.x)), r(Double(p.y)), s.times.count == s.points.count ? s.times[i].rounded() : 0]
            },
            "candidates": s.candidates.map { ["text": $0.lowercased()] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        buffer.append(line)
        if buffer.count >= 10 { flush() }
    }

    /// 连写的拼音切成词表里的单元（切不开返回 nil）。
    private static func segment(_ s: String, _ contains: (String) -> Bool) -> [String]? {
        let c = Array(s)
        guard !c.isEmpty else { return nil }
        var prev = [Int?](repeating: nil, count: c.count + 1)
        var ok = [Bool](repeating: false, count: c.count + 1)
        ok[0] = true
        for i in 0..<c.count where ok[i] {
            for j in (i + 1)...c.count where !ok[j] && contains(String(c[i..<j])) { ok[j] = true; prev[j] = i }
        }
        guard ok[c.count] else { return nil }
        var out: [String] = []
        var j = c.count
        while j > 0, let i = prev[j] { out.insert(String(c[i..<j]), at: 0); j = i }
        return out
    }

    private static func dayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }

    /// 追加到当天的文件，并打乱整份文件的笔画顺序（看不出先后，拼不出句子）。
    private static func append(_ lines: [String], day: String) {
        let dir = directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(day)-daily.jsonl")
        var strokes = ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init).filter { $0.contains("\"type\":\"stroke\"") }
        strokes += lines
        strokes.shuffle()
        let header = "{\"mode\":\"daily\",\"type\":\"session\"}"
        try? ([header] + strokes).joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - 菜单用

    /// 本机已记的笔数。
    static func count() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "jsonl" }.reduce(0) { n, url in
            n + ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\"type\":\"stroke\"").count - 1
        }
    }

    func deleteAll() {
        buffer = []
        queue.sync { try? FileManager.default.removeItem(at: Self.directory) }
    }
}
