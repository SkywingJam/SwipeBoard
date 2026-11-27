import AppKit
import Carbon
import SwipeCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: KeyboardPanel!
    private var controller: InputController!
    private var hotKey: HotKey?
    private var statusItem: NSStatusItem!
    private let inputSource = InputSourceGuard()
    private var mouseMonitor: Any?
    private var testBench: TestBenchWindow?
    private let dockIcon = DockIconPanel()
    private let fullscreen = FullscreenWatcher()

    /// 用户想要的状态：隐藏、显示、收起成贴边小图标。
    private enum Mode { case hidden, shown, docked }
    private var mode: Mode = .hidden
    /// 因为前台 App 全屏而暂时藏起来（键盘和小图标都不显示）。
    private var suppressedByFullscreen = false
    private var autoHideInFullscreen: Bool {
        get { UserDefaults.standard.object(forKey: "autoHideInFullscreen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoHideInFullscreen") }
    }
    private var gestureAvailable = false
    private let daily = DailyRecorder()
    /// 滑动删词开始时的前台 App；松手时焦点不在它上面就不删。
    private var deleteTargetPID: pid_t?
    /// 删除预览读取的序号，只认最新一次。
    private var deletePreviewSeq = 0
    private let systemCandidates = SystemCandidates()

    func applicationDidFinishLaunching(_ note: Notification) {
        let languages = Self.loadLanguages()
        guard !languages.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "找不到英文词表 words-en.txt"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        controller = InputController(sink: EventTextSink(), languages: languages)
        // 识别放到后台（每笔几十毫秒，放在主线程会让松手那一下掉帧），结果回主线程出字。
        let recognitionQueue = DispatchQueue(label: "SwipeBoard.Recognition", qos: .userInteractive)
        controller.runRecognition = { work, done in
            recognitionQueue.async {
                let info = work()
                DispatchQueue.main.async { done(info) }
            }
        }
        // 日常记录（菜单里打开，默认关）。测试平台运行时会临时接管这个回调。
        controller.onEvent = { [weak self] e in self?.daily.handle(e) }
        let view = KeyboardView(controller: controller)
        controller.onChange = { [weak view] in view?.needsDisplay = true }
        controller.onLanguageChange = { [weak self] lang in
            guard let self, self.panel.isVisible else { return }
            self.switchInputSource(to: lang.kind)
        }
        panel = KeyboardPanel(view: view)

        // 中文模式：每次输入后读系统拼音的候选，显示在键盘上；点了就选中。
        systemCandidates.onChange = { [weak view] titles in view?.systemCandidates = titles }
        view.afterInput = { [weak self] in
            guard let self else { return }
            if self.controller.language.kind == .pinyin { self.systemCandidates.refreshSoon() } else { self.systemCandidates.clear() }
        }
        view.onPickSystem = { [weak self] i in self?.pickSystemCandidate(i) }
        // 滑动删词的预览：选区变了就读一下选中的文字（等目标 App 处理完按键）。
        // 每次读都带上序号，只用最新一次的结果：前一次手势或前一次选区的迟到结果不覆盖预览。
        view.onDeleteSelectionChange = { [weak self, weak view] in
            guard let self else { return }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if self.deleteTargetPID == nil { self.deleteTargetPID = front }
            self.deletePreviewSeq += 1
            let seq = self.deletePreviewSeq
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                self?.systemCandidates.readSelectedText { text in
                    guard let self, seq == self.deletePreviewSeq, self.controller.pendingDeleteCount > 0,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == self.deleteTargetPID else { return }
                    view?.deletePreview = text
                }
            }
        }
        view.isDeleteTargetUnchanged = { [weak self] in
            guard let self else { return true }
            let target = self.deleteTargetPID
            self.deleteTargetPID = nil
            self.deletePreviewSeq += 1
            return target == nil || target == NSWorkspace.shared.frontmostApplication?.processIdentifier
        }

        // 在键盘外点鼠标（换光标位置、点输入法候选窗）后，不再接着之前的状态补空格或整词删除。
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.controller.breakContext()
        }

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.toggle()
        }

        // 拖到屏幕左右边缘外：收起成贴边小图标；点图标展开。
        panel.onDock = { [weak self] edge, y in
            // 甩出去的判断是延迟执行的：这期间用户已经用快捷键隐藏、或全屏把键盘藏起来了，就不再收起成图标。
            guard let self, self.mode == .shown, !self.suppressedByFullscreen, self.panel.isVisible else { return }
            self.dockIcon.dock(on: edge, y: y, screen: self.panel.screen)
            self.mode = .docked
            self.apply()
        }
        dockIcon.onTap = { [weak self] in
            self?.mode = .shown
            self?.apply()
        }

        // 四指轻点触控板：开关键盘（用私有框架，加载失败就没有这个功能）。
        TrackpadGestures.shared.onFourFingerTap = { [weak self] in self?.toggle() }
        gestureAvailable = TrackpadGestures.shared.start()

        // 前台 App 全屏时自动藏起来，退出全屏再恢复。
        fullscreen.onChange = { [weak self] full in
            guard let self else { return }
            self.suppressedByFullscreen = full && self.autoHideInFullscreen && self.mode != .hidden
            self.apply()
        }
        fullscreen.start()
        setUpStatusItem()

        // 第一次运行会弹出系统授权提示。
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        if CommandLine.arguments.contains("--show") { show() }
        if CommandLine.arguments.contains("--test-bench") { openTestBench() }
        if let i = CommandLine.arguments.firstIndex(of: "--probe-gesture"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let g = TrackpadGestures.shared
                try? "available=\(self.gestureAvailable) devices=\(g.deviceCount) frames=\(g.frameCount)\n"
                    .write(toFile: out, atomically: true, encoding: .utf8)
            }
        }
        // 调试：--probe-delete-preview 在 2 秒后按住退格往左滑 1.3 个键宽，停 4 秒再松手。
        if CommandLine.arguments.contains("--probe-delete-preview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                (self?.panel.keyboardView as? KeyboardView)?.simulateBackspaceSlide(keys: 1.3, hold: 4)
            }
        }
        // 调试：--probe-drag <文件> 在真实窗口里模拟拖动缩放，记下每一步的耗时，结束后恢复大小。
        // （移动由系统拖动，不经过我们的代码，见 --probe-native-drag。）
        if let i = CommandLine.arguments.firstIndex(of: "--probe-drag"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                let saved = self.panel.placement
                // PROBE_WIDTH=0.9：先把键盘设成屏幕宽度的这个比例再测。
                if let w = ProcessInfo.processInfo.environment["PROBE_WIDTH"].flatMap(Double.init) {
                    var p = saved; p.width = w; p.centerX = 0.5; p.bottom = 0.02
                    self.panel.setPlacement(p)
                    self.panel.keyboardView.displayIfNeeded()
                }
                var log = "键盘 \(Int(self.panel.frame.width))×\(Int(self.panel.frame.height)) pt，缩放 \(self.panel.backingScaleFactor)\n"
                func run(_ name: String, resize: Bool, steps: Int, dx: CGFloat, dy: CGFloat) {
                    let f = self.panel.frame
                    let start = resize ? CGPoint(x: f.maxX - 10, y: f.maxY - 10) : CGPoint(x: f.midX, y: f.maxY - 10)
                    let view = self.panel.keyboardView as? KeyboardView
                    if resize { view?.setResizingForProbe(true) }
                    self.panel.dragBegin(resize: resize, at: start)
                    var ms: [Double] = []
                    var phases: [String: Double] = [:]
                    KeyboardView.drawCount = 0
                    let t0 = ProcessInfo.processInfo.systemUptime
                    for k in 1...steps {
                        let s = CGFloat(k) / CGFloat(steps)
                        let t = Date()
                        self.panel.dragUpdate(to: CGPoint(x: start.x + dx * s, y: start.y + dy * s), time: t0 + Double(k) * 0.3)
                        phases["setFrame", default: 0] += Date().timeIntervalSince(t) * 1000
                        let t2 = Date()
                        CATransaction.flush()
                        phases["flush", default: 0] += Date().timeIntervalSince(t2) * 1000
                        ms.append(Date().timeIntervalSince(t) * 1000)
                    }
                    self.panel.dragEnd(at: CGPoint(x: start.x + dx, y: start.y + dy), time: t0 + Double(steps) * 0.3 + 2)
                    if resize {
                        let t = Date()
                        view?.setResizingForProbe(false)
                        view?.displayIfNeeded()
                        CATransaction.flush()
                        log += String(format: "松手后整块重画：%.1f ms\n", Date().timeIntervalSince(t) * 1000)
                    }
                    log += "draw 调用 \(KeyboardView.drawCount) 次；累计耗时 \(phases.mapValues { Int($0) })\n"
                    ms.sort()
                    log += String(format: "%@：%d 步，中位数 %.1f ms，95%% %.1f ms，最长 %.1f ms\n", name, steps,
                                  ms[ms.count / 2], ms[Int(Double(ms.count) * 0.95)], ms.last!)
                }
                run("缩放", resize: true, steps: 30, dx: -60, dy: 0)
                self.panel.setPlacement(saved)
                try? log.write(toFile: out, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
        // 调试：--probe-native-drag <文件> 发真实的鼠标事件拖动键盘顶部横条（慢拖、快甩、拖出边缘），
        // 检查系统拖动下的收起和位置保存。会移动真实光标，结束后恢复键盘位置。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-native-drag"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            show()
            let saved = panel.placement
            var log = ""
            func state() -> String { "状态 \(mode)，键盘可见 \(panel.isVisible)，左边 \(Int(panel.frame.minX))" }
            func reset() { panel.setPlacement(saved); mode = .shown; apply() }
            /// 从横条中间按下，用 duration 秒平滑拖动 dx，停 hold 秒再松手。在后台线程发事件，主线程空出来处理拖动。
            func drag(dx: CGFloat, duration: Double, hold: Double, grip: Bool = false, then: @escaping () -> Void) {
                let f = panel.frame
                let h = NSScreen.screens[0].frame.height
                let start = CGPoint(x: grip ? f.maxX - 12 : f.midX, y: h - (f.maxY - 6))
                DispatchQueue.global().async {
                    func post(_ type: CGEventType, _ p: CGPoint) {
                        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    }
                    post(.mouseMoved, start); usleep(100_000)
                    post(.leftMouseDown, start); usleep(50_000)
                    let steps = max(2, Int(duration * 60))
                    for k in 1...steps {
                        post(.leftMouseDragged, CGPoint(x: start.x + dx * CGFloat(k) / CGFloat(steps), y: start.y))
                        usleep(useconds_t(duration / Double(steps) * 1_000_000))
                    }
                    usleep(useconds_t(hold * 1_000_000))
                    post(.leftMouseUp, CGPoint(x: start.x + dx, y: start.y))
                    usleep(400_000)
                    DispatchQueue.main.async(execute: then)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                let x0 = Int(panel.frame.minX)
                drag(dx: -150, duration: 1.0, hold: 0.3) { [self] in
                    log += "1. 慢拖 150pt（1 秒）停 0.3 秒松手：原左边 \(x0)，\(state())（应为 shown、可见、左移约 150）\n"
                    reset()
                    drag(dx: -250, duration: 0.1, hold: 0.6) { [self] in
                        log += "2. 快甩 250pt（0.1 秒），停 0.6 秒才松手：\(state())（应为 docked）\n"
                        reset()
                        drag(dx: -(panel.frame.minX + panel.frame.width * 0.6), duration: 1.5, hold: 0.3) { [self] in
                            log += "3. 慢慢拖出左边缘：\(state())（应为 docked）\n"
                            reset()
                            let w0 = panel.frame.width
                            drag(dx: -100, duration: 1.0, hold: Double(ProcessInfo.processInfo.environment["PROBE_RESIZE_HOLD"] ?? "") ?? 2.5, grip: true) { [self] in
                                let kv = panel.keyboardView
                                log += "4. 拖右上角缩小（左移 100pt）：宽 \(Int(w0)) → \(Int(panel.frame.width))（应约少 200），"
                                    + "键盘视图 \(kv.frame.size) 填满容器 \(kv.frame == panel.contentView!.bounds)，不透明度 \(kv.alphaValue)，"
                                    + "图层数 \(panel.contentView!.layer!.sublayers?.count ?? 0)（应为 1，快照已移除），保存的宽度比例 \(String(format: "%.3f", panel.placement.width))\n"
                                reset()
                                try? log.write(toFile: out, atomically: true, encoding: .utf8)
                                NSApp.terminate(nil)
                            }
                        }
                    }
                }
            }
        }
        // 调试：--probe-daily <结果文件> 检查日常记录：正常接受、点候选、密码框里、罕见词四种情况。
        // 要配环境变量 SWIPEBOARD_DAILY_DIR（open --env）把记录写到别的文件夹；结束后恢复记录开关。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-daily"), i + 1 < CommandLine.arguments.count,
           ProcessInfo.processInfo.environment["SWIPEBOARD_DAILY_DIR"] != nil {
            let out = CommandLine.arguments[i + 1]
            let wasEnabled = daily.enabled
            daily.enabled = true
            controller.suppressOutput = true
            show()
            let c = controller!
            func key(_ a: KeyAction) -> Key { KeyboardLayout.keys(for: .letters).first { $0.action == a }! }
            let space = key(.space), period = KeyboardLayout.keys(for: .letters).first { $0.label == "." }!
            var rare = "?"
            if let url = Lexicon.url(named: "words-en"), let e = try? Lexicon.loadEntries(from: url) {
                rare = e.dropFirst(30000).first { $0.word.count >= 6 && $0.word.allSatisfy(\.isLetter) }?.word ?? "?"
            }
            var log = ""
            var secureWindow: NSWindow?
            let steps: [(Double, () -> Void)] = [
                (1.5, { c.swipe(SwipeRecognizer.keyPath(for: "hello")) }),
                (0.6, { c.tap(space) }),
                (0.3, { c.swipe(SwipeRecognizer.keyPath(for: "hello")) }),
                (0.6, { c.pickCandidate(1); log += "点的候选：\(c.candidates.count > 1 ? c.candidates[1] : "-")\n"; c.tap(period) }),
                (0.3, {
                    let w = NSWindow(contentRect: CGRect(x: 200, y: 200, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
                    w.isReleasedWhenClosed = false
                    let field = NSSecureTextField(frame: CGRect(x: 20, y: 25, width: 260, height: 24))
                    w.contentView?.addSubview(field)
                    NSApp.activate(ignoringOtherApps: true)
                    w.makeKeyAndOrderFront(nil)
                    w.makeFirstResponder(field)
                    secureWindow = w
                }),
                (0.8, { log += "密码框时安全输入：\(IsSecureEventInputEnabled())\n"; c.swipe(SwipeRecognizer.keyPath(for: "world")) }),
                (0.6, { c.tap(space) }),
                (0.3, { secureWindow?.close(); secureWindow = nil }),
                (0.8, { log += "罕见词（排名 3 万以后）：\(rare)\n"; c.swipe(SwipeRecognizer.keyPath(for: rare)); c.whenIdle { log += "  认成：\(c.candidates.first ?? "-")\n" } }),
                (0.6, { c.tap(space) }),
                (0.3, { [self] in
                    daily.flush(wait: true)
                    let files = (try? FileManager.default.contentsOfDirectory(at: DailyRecorder.directory, includingPropertiesForKeys: nil)) ?? []
                    for f in files {
                        let text = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
                        log += "文件 \(f.lastPathComponent)：\n" + text.split(separator: "\n").map { line -> String in
                            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return "  ?" }
                            return o["type"] as? String == "stroke"
                                ? "  笔画 答案=\(o["label"] ?? "") 来源=\(o["labelSource"] ?? "") 点数=\((o["points"] as? [Any])?.count ?? 0) 字段=\(o.keys.sorted())"
                                : "  头 \(o)"
                        }.joined(separator: "\n") + "\n"
                    }
                    daily.enabled = wasEnabled
                    try? log.write(toFile: out, atomically: true, encoding: .utf8)
                    NSApp.terminate(nil)
                }),
            ]
            var t = 0.0
            for (delay, act) in steps { t += delay; DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: act) }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--probe-ime"), i + 1 < CommandLine.arguments.count {
            IMEProbe.run(output: CommandLine.arguments[i + 1], inputSource: inputSource, sink: EventTextSink())
        }
        if CommandLine.arguments.contains("--bench-selftest") {
            openTestBench()
            let view = panel.keyboardView as? KeyboardView
            testBench?.runSelfTest(swipe: { view?.simulateSwipe(units: $0) }, done: { paths in
                // 自检记录挪到 selftest 子文件夹，不和真人记录混在一起；清单写到固定位置，方便外部检查。
                let dir = SessionRecorder.directory.appendingPathComponent("selftest", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let moved = paths.map { p -> String in
                    let dest = dir.appendingPathComponent((p as NSString).lastPathComponent)
                    try? FileManager.default.moveItem(at: URL(fileURLWithPath: p), to: dest)
                    return dest.path
                }
                let out = dir.appendingPathComponent("selftest-done.txt")
                try? moved.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
            })
        }
    }

    /// 英文必有；系统启用了“拼音 - 简体”且有拼音词表时，再加中文。
    static func loadLanguages() -> [Language] {
        guard let enURL = Lexicon.defaultURL(), let en = try? Lexicon.load(from: enURL) else { return [] }
        var langs = [Language(label: "EN", kind: .english,
                              recognizer: (try? PathDecoder.load("words-en")).flatMap { $0 }
                                ?? PathDecoder(entries: en.map { ($0.0, $0.1, nil) }, joiner: " "))]
        if InputSourceGuard.pinyinAvailable, let zhURL = Lexicon.url(named: "pinyin-zh"),
           let zh = try? Lexicon.loadEntries(from: zhURL) {
            let decoder = PathDecoder(entries: zh.map { ($0.word, $0.count, $0.hint) }, joiner: "")
            langs.append(Language(label: "中", kind: .pinyin, recognizer: decoder))
        }
        return langs
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "SwipeBoard")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    /// 快捷键、四指轻点、菜单：显示 ↔ 隐藏；收起状态下展开；全屏被藏起来时也直接显示（用户主动要用）。
    @objc func toggle() {
        if suppressedByFullscreen {
            suppressedByFullscreen = false
            mode = .shown
        } else {
            mode = mode == .shown ? .hidden : .shown
        }
        apply()
    }

    func show() {
        mode = .shown
        suppressedByFullscreen = false
        apply()
    }

    func hide() {
        mode = .hidden
        apply()
    }

    /// 按 mode 和全屏状态决定键盘、小图标显示哪个。
    private func apply() {
        let wantKeyboard = mode == .shown && !suppressedByFullscreen
        let wantIcon = mode == .docked && !suppressedByFullscreen
        if wantKeyboard && !panel.isVisible {
            controller.reset()
            switchInputSource(to: controller.language.kind)
            panel.placeOnCurrentScreen()
            panel.orderFrontRegardless()
        } else if !wantKeyboard && panel.isVisible {
            panel.orderOut(nil)
            systemCandidates.clear()
            controller.reset()
            inputSource.restore()
            daily.flush()
        }
        if wantIcon { dockIcon.orderFrontRegardless() } else { dockIcon.orderOut(nil) }
    }

    /// 切换系统输入法。
    ///
    /// macOS 的已知问题：后台程序切到中日韩输入法后，前台 App 要重新获得焦点才生效，
    /// 在那之前打的字还按英文处理（2026-11-27 在 TextEdit 里复现过）。所以切到拼音后，
    /// 让本程序短暂激活一下，再把焦点还给原来的 App。
    private func switchInputSource(to kind: Language.Kind) {
        guard inputSource.activate(for: kind) else { NSSound.beep(); return }
        guard kind == .pinyin,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            front.activate()
        }
    }

    /// 选中第 i 个系统候选：先对候选按钮执行“按下”，不行就发数字键（系统拼音用 1–9、0 选当前页的候选）。
    private func pickSystemCandidate(_ i: Int) {
        systemCandidates.pick(i) { [weak self] ok in
            guard let self else { return }
            if !ok, i < 10 {
                EventTextSink().insert(i == 9 ? "0" : String(i + 1))
            }
            self.controller.breakContext()
            self.systemCandidates.refreshSoon()
        }
    }

    @objc func toggleAutoHide() {
        autoHideInFullscreen.toggle()
        suppressedByFullscreen = fullscreen.isFullscreen && autoHideInFullscreen && mode != .hidden
        apply()
    }

    @objc func pickSize(_ sender: NSMenuItem) {
        var p = panel.placement
        p.width = KeyboardPanel.Placement.presets[sender.tag].1
        panel.setPlacement(p)
    }

    @objc func openTestBench() {
        if testBench == nil {
            testBench = TestBenchWindow(controller: controller,
                                        showKeyboard: { [weak self] in
                                            guard let self, !self.panel.isVisible else { return }
                                            self.show()
                                        },
                                        panelSize: { [weak self] in self?.panel.frame.size ?? .zero })
        }
        testBench?.open()
    }

    @objc func resetPlacement() {
        panel.setPlacement(KeyboardPanel.Placement())
    }

    @objc func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

extension AppDelegate: NSMenuDelegate {
    // 每次打开菜单时重建，权限状态保持最新。
    @objc func toggleDaily() { daily.enabled.toggle() }

    @objc func openDailyFolder() {
        daily.flush(wait: true)
        try? FileManager.default.createDirectory(at: DailyRecorder.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(DailyRecorder.directory)
    }

    @objc func deleteDaily() {
        let alert = NSAlert()
        alert.messageText = "删除全部日常记录？"
        alert.informativeText = "本机记下的 \(DailyRecorder.count()) 笔日常滑动会被删除，不能恢复。已经整理进评测数据仓库的不受影响。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { daily.deleteAll() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        daily.flush(wait: true)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let toggleItem = NSMenuItem(title: mode == .shown && !suppressedByFullscreen ? "隐藏键盘" : "显示键盘",
                                    action: #selector(toggle), keyEquivalent: " ")
        toggleItem.keyEquivalentModifierMask = [.control, .option]
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(NSMenuItem(title: gestureAvailable ? "四指轻点触控板：显示/隐藏键盘" : "四指轻点：不可用（读不到触控板）",
                                action: nil, keyEquivalent: ""))
        let fsItem = NSMenuItem(title: "前台 App 全屏时自动隐藏", action: #selector(toggleAutoHide), keyEquivalent: "")
        fsItem.target = self
        fsItem.state = autoHideInFullscreen ? .on : .off
        menu.addItem(fsItem)
        menu.addItem(NSMenuItem(title: "把键盘拖出屏幕左右边缘可收起成小图标", action: nil, keyEquivalent: ""))

        let sizeItem = NSMenuItem(title: "大小", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let current = panel.placement.width
        for (i, preset) in KeyboardPanel.Placement.presets.enumerated() {
            let item = NSMenuItem(title: "\(preset.0)（屏幕宽度 \(Int(preset.1 * 100))%）", action: #selector(pickSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = abs(current - preset.1) < 0.01 ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)
        let resetItem = NSMenuItem(title: "恢复默认大小和位置", action: #selector(resetPlacement), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)
        let benchItem = NSMenuItem(title: "测试平台…", action: #selector(openTestBench), keyEquivalent: "")
        benchItem.target = self
        menu.addItem(benchItem)
        let dailyItem = NSMenuItem(title: "记录日常滑动（只存在本机，用于改进识别）", action: #selector(toggleDaily), keyEquivalent: "")
        dailyItem.target = self
        dailyItem.state = daily.enabled ? .on : .off
        menu.addItem(dailyItem)
        let n = DailyRecorder.count()
        if daily.enabled || n > 0 {
            let open = NSMenuItem(title: "    已记 \(n) 笔，打开文件夹", action: #selector(openDailyFolder), keyEquivalent: "")
            open.target = self
            menu.addItem(open)
            let del = NSMenuItem(title: "    删除全部日常记录…", action: #selector(deleteDaily), keyEquivalent: "")
            del.target = self
            menu.addItem(del)
        }
        menu.addItem(.separator())
        if AXIsProcessTrusted() {
            menu.addItem(NSMenuItem(title: "辅助功能权限：已授权", action: nil, keyEquivalent: ""))
        } else {
            let item = NSMenuItem(title: "辅助功能权限：未授权（点此打开设置）", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 SwipeBoard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

/// `SwipeBoard --snapshot out.png [word]`：离屏画一张键盘截图（含一次模拟滑动），不需要任何权限。
enum Snapshot {
    final class NullSink: TextSink {
        var text = ""
        func insert(_ s: String) { text += s }
        func deleteBackward(_ n: Int) { text.removeLast(min(n, text.count)) }
        func pressReturn() {}
        func moveCursor(by steps: Int) {}
        func deleteWords(_ count: Int) {}
        func extendSelectionByWords(_ delta: Int) {}
        func collapseSelection() {}
        func deleteSelection() {}
        func undo() {}
    }

    static func run(path: String, word: String, chinese: Bool) -> Int32 {
        let langs = AppDelegate.loadLanguages()
        guard !langs.isEmpty else { return 1 }
        let sink = NullSink()
        let controller = InputController(sink: sink, languages: langs)
        if chinese {
            guard langs.count > 1 else { print("没有中文（系统拼音未启用或缺词表）"); return 1 }
            controller.tap(KeyboardLayout.keys(for: .letters).first { $0.action == .globe }!)
        }
        let view = KeyboardView(controller: controller)
        let w: CGFloat = 1200
        view.frame = CGRect(x: 0, y: 0, width: w, height: KeyboardView.height(forWidth: w))
        var rng = SeededRandom(seed: 3)
        view.simulateSwipe(units: SwipeSynth.path(for: word, noise: 0.2, rng: &rng))
        // 截图用的假系统候选（TextEdit 里 nihao 的实测结果）。
        if chinese, CommandLine.arguments.contains("--fake-system") {
            view.systemCandidates = ["你好", "👋", "你号", "你", "你哈", "尼", "泥", "腻", "妮", "拟"]
        }
        print("模拟滑动 \(word) → 插入 \(sink.text.debugDescription)，候选 \(controller.candidates)")
        guard let rep = view.snapshot() else { return 1 }
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { print(error); return 1 }
        print("已写入 \(path)")
        return 0
    }
}

/// `SwipeBoard --bench-draw 输出.json`：离屏测键盘重画的耗时，并检查分层重画有没有漏画。
/// 宽 2380 pt、1 倍缩放，像素数相当于 4K 电视上 62% 宽的键盘（1190 pt × 2 倍）。
///
/// 键盘分成几层，每层只重画被要求重画的范围（见 KeyboardView “分层重画”）。这里按窗口里的做法模拟：
/// 每层留一张“屏幕上的图”，每个事件之后只把被要求重画的范围清空再画，计时。结果：
/// - draw_frame：滑动时每移动一步的重画耗时（模拟滑 “weather”）。
/// - draw_tap：点一个键，按下和松开各算一次。
/// - draw_toggle：切换大小写、符号层、语言后的那一次重画（松开键时）。
/// - draw_release：滑动松手、候选栏出新候选时的那一次重画（不含识别，识别在后台）。
/// - draw_full：整块键盘重画一次（第一次显示、缩放松手时），即每层各整层重画一次的总和。
/// - draw_stale_px：每个事件之后，把每层“屏幕上的图”和整层重画的结果逐像素比较，最多有几个像素不同。
///   不是 0 说明有该重画的地方没通知重画（比如旧轨迹没擦掉、按下的高亮没消失）。
enum DrawBench {
    static func run(path: String) -> Int32 {
        let langs = AppDelegate.loadLanguages()
        guard !langs.isEmpty else { return 1 }
        let controller = InputController(sink: Snapshot.NullSink(), languages: langs)
        let view = KeyboardView(controller: controller)
        controller.onChange = { [weak view] in view?.needsDisplay = true }
        let w = CGFloat(Double(ProcessInfo.processInfo.environment["BENCH_DRAW_WIDTH"] ?? "") ?? 2380)
        // 高度取整：位图按整像素分配，带小数的高度翻转后会让所有内容错开不到一个像素。
        view.frame = CGRect(x: 0, y: 0, width: w, height: KeyboardView.height(forWidth: w).rounded())
        let layers: [NSView] = [view] + view.paintLayers
        let size = view.bounds.size

        func bitmap() -> NSBitmapImageRep {
            NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        }
        /// 在 rep 上画 v 的 rects 范围（先清空）。视图是上下翻转的坐标，画之前把上下翻过来。
        func paint(_ v: NSView, _ rects: [CGRect], into rep: NSBitmapImageRep) {
            let ctx = NSGraphicsContext(bitmapImageRep: rep)!
            let flipped = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = flipped
            flipped.cgContext.translateBy(x: 0, y: size.height)
            flipped.cgContext.scaleBy(x: 1, y: -1)
            for r in rects {
                flipped.saveGraphicsState()
                NSColor.clear.set()
                r.fill(using: .copy)
                NSBezierPath(rect: r).setClip()
                v.draw(r)
                flipped.restoreGraphicsState()
            }
            flipped.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
        }
        /// 每层“屏幕上的图”。
        let shown = layers.map { _ in bitmap() }

        /// 把记下的重画范围按层合并后画到“屏幕上的图”上，返回耗时（毫秒）。
        func flush() -> Double {
            let pending = PaintView.pending
            PaintView.pending = []
            var total = 0.0
            for (i, v) in layers.enumerated() {
                let rects = pending.filter { $0.view === v }.map(\.rect)
                guard let first = rects.first else { continue }
                // 窗口里 AppKit 会把重画范围扩到整像素，这里同样处理（1 倍缩放，点即像素）。
                let u = rects.dropFirst().reduce(first) { $0.union($1) }.integral
                let t = Date()
                paint(v, [u], into: shown[i])
                total += Date().timeIntervalSince(t) * 1000
            }
            return total
        }

        var stale = 0
        var staleAt = ""
        /// 每层“屏幕上的图”和整层重画逐像素比较。
        func check(_ step: String) {
            for (i, v) in layers.enumerated() {
                let fresh = bitmap()
                paint(v, [v.bounds], into: fresh)
                let a = shown[i].bitmapData!, b = fresh.bitmapData!
                var diff = 0
                for k in Swift.stride(from: 0, to: shown[i].bytesPerRow * shown[i].pixelsHigh, by: 4) {
                    if abs(Int(a[k]) - Int(b[k])) > 8 || abs(Int(a[k + 1]) - Int(b[k + 1])) > 8
                        || abs(Int(a[k + 2]) - Int(b[k + 2])) > 8 || abs(Int(a[k + 3]) - Int(b[k + 3])) > 8 { diff += 1 }
                }
                if diff > stale { stale = diff; staleAt = "\(step)（第 \(i) 层）" }
            }
        }

        PaintView.recording = true
        view.needsDisplay = true
        for (i, v) in layers.enumerated() { paint(v, [v.bounds], into: shown[i]) }
        PaintView.pending = []

        var rng = SeededRandom(seed: 9)
        let units = SwipeSynth.path(for: "weather", noise: 0.2, rng: &rng)
        var frame: [Double] = []
        var release: [Double] = []
        for round in 0..<3 {
            view.beginForBench(units: units)
            _ = flush(); check("滑动按下")
            for (k, p) in units.dropFirst().enumerated() {
                view.moveForBench(unit: p)
                let ms = flush()
                if round > 0 { frame.append(ms) }   // 第一轮预热
                if round == 0, k % 5 == 0 { check("滑动中") }
            }
            view.endForBench(unit: units.last!)
            let ms = flush()
            if round > 0 { release.append(ms) }
            check("滑动松手")
        }

        var tap: [Double] = []
        for round in 0..<2 {
            for c in "qwertyuiopasdfghjkl" {
                guard let k = KeyboardLayout.keys(for: .letters).first(where: { $0.label == String(c) }) else { continue }
                view.beginForBench(units: [k.center])
                let down = flush()
                if round == 0 { check("按下 \(c)") }
                view.endForBench(unit: k.center)
                let up = flush()
                if round == 0 { check("松开 \(c)") }
                if round > 0 { tap += [down, up] }
            }
        }

        // 其他手势：Shift、退格左滑删词再滑回、空格滑动移动光标，只检查漏画。
        func center(_ a: KeyAction) -> CGPoint { KeyboardLayout.keys(for: controller.layer).first { $0.action == a }!.center }
        let shift = center(.shift)
        view.beginForBench(units: [shift]); view.endForBench(unit: shift); _ = flush(); check("点 Shift")
        let bs = center(.backspace)
        view.beginForBench(units: [bs]); _ = flush()
        for k in 1...20 { view.moveForBench(unit: CGPoint(x: bs.x - CGFloat(k) * 0.1, y: bs.y)); _ = flush(); check("退格左滑") }
        for k in (0...19).reversed() { view.moveForBench(unit: CGPoint(x: bs.x - CGFloat(k) * 0.1, y: bs.y)); _ = flush(); check("退格滑回") }
        view.endForBench(unit: bs); _ = flush(); check("退格松手")
        let sp = center(.space)
        view.beginForBench(units: [sp]); _ = flush()
        for k in 1...10 { view.moveForBench(unit: CGPoint(x: sp.x + CGFloat(k) * 0.1, y: sp.y)); _ = flush(); check("空格滑动") }
        view.endForBench(unit: CGPoint(x: sp.x + 1, y: sp.y)); _ = flush(); check("空格松手")
        // 切换大小写、符号层、语言：按键层整体换样子。
        var toggle: [Double] = []
        for round in 0..<3 {
            for (a, name) in [(KeyAction.shift, "Shift"), (.shift, "Shift"), (.toggleLayer, "符号层"), (.toggleLayer, "字母层"),
                              (.globe, "切换语言"), (.globe, "切换语言")] {
                let k = center(a)
                view.beginForBench(units: [k]); _ = flush()
                view.endForBench(unit: k)
                let ms = flush()
                if round > 0 { toggle.append(ms) }
                if round == 0 { check(name) }
            }
        }

        PaintView.recording = false
        // 整块重画（第一次显示、缩放松手）：窗口里每层各自整层重画，加起来。背景由图层合成，不算在内。
        var full: [Double] = []
        let reps = layers.map { _ in bitmap() }
        for _ in 0..<5 {
            let t = Date()
            for (i, v) in layers.enumerated() { paint(v, [v.bounds], into: reps[i]) }
            full.append(Date().timeIntervalSince(t) * 1000)
        }
        func q(_ a: [Double], _ p: Double) -> Double { let s = a.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }
        let out: [String: Double] = [
            "draw_frame_p50_ms": q(frame, 0.5), "draw_frame_p95_ms": q(frame, 0.95),
            "draw_tap_p95_ms": q(tap, 0.95), "draw_toggle_p95_ms": q(toggle, 0.95), "draw_release_p95_ms": q(release, 0.95),
            "draw_full_ms": q(full, 0.5), "draw_stale_px": Double(stale),
        ]
        print(out)
        if stale > 0 { print("漏画最多的一步：\(staleAt)") }
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return 1 }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil ? 0 : 1
    }
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--bench-draw"), i + 1 < args.count {
    _ = NSApplication.shared
    exit(DrawBench.run(path: args[i + 1]))
}
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    _ = NSApplication.shared
    exit(Snapshot.run(path: args[i + 1], word: i + 2 < args.count ? args[i + 2] : "hello",
                      chinese: args.contains("--zh")))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
