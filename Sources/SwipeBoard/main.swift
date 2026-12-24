import AppKit
import Carbon
import SwipeCore

final class AppDelegate: NSObject, NSApplicationDelegate, SettingsHost {
    private var panel: KeyboardPanel!
    private var controller: InputController!
    private var hotKey: HotKey?
    private var statusItem: NSStatusItem!
    private let inputSource = InputSourceGuard()
    private var inputSourceDeferred = false
    private var mouseMonitor: Any?
    private var testBench: TestBenchWindow?
    private let dockIcon = DockIconPanel()
    private let fullscreen = FullscreenWatcher()

    /// 用户想要的状态：隐藏、显示、收起成贴边小图标。
    private var visibility = KeyboardVisibility()
    private var mode: KeyboardVisibility.Mode { visibility.mode }
    /// 因为前台 App 全屏而暂时藏起来（键盘和小图标都不显示）。
    private var suppressedByFullscreen = false
    var autoHideInFullscreen: Bool {
        get { UserDefaults.standard.object(forKey: "autoHideInFullscreen") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "autoHideInFullscreen")
            suppressedByFullscreen = fullscreen.isFullscreen && newValue && mode != .hidden
            apply()
        }
    }
    /// 跟着输入框（设置里打开，默认关）：点进文本框时自动弹出键盘，放到光标附近。
    var followFocus: Bool {
        get { UserDefaults.standard.bool(forKey: "followFocus") }
        set {
            UserDefaults.standard.set(newValue, forKey: "followFocus")
            focusFollower.enhanced = newValue
            if panel.isVisible { panel.placeOnCurrentScreen() }
        }
    }
    private let focusFollower = FocusFollower()
    /// 最近一次在前台的别的 App（不算本程序），用来判断是不是真的换了 App。
    private var lastFrontPID: pid_t?
    /// 个人词库读取失败（文件坏了或版本不认识）：不再写回，免得把原文件覆盖成空的。
    private var learnedWordsReadOnly = false
    /// 探针默认不读写个人词库。调试学习时用 SWIPEBOARD_LEXICON 指定临时文件。
    private lazy var learnedWordsURL = UserLexicon.persistenceURL(
        arguments: CommandLine.arguments, overridePath: ProcessInfo.processInfo.environment["SWIPEBOARD_LEXICON"])
    /// 跟着输入框：键盘上次是按哪个输入框摆的（屏幕坐标）。
    private var placedField: CGRect?
    private let learningQueue = DispatchQueue(label: "SwipeBoard.Learning", qos: .utility)
    /// 焦点是不是密码框（见 FocusSecureTracker）：换焦点、点鼠标、换 App 时作废，键盘显示着时在后台重读，显示键盘时一定重读。
    private let focusSecure = FocusSecureTracker()
    /// 读得到触控板（触控板重连后会重新取设备，所以每次现读）。
    var gestureAvailable: Bool { TrackpadGestures.shared.deviceCount > 0 }
    private let dictation = Dictation()
    private var noticeSerial = 0
    private lazy var settings = SettingsWindow(host: self)
    private let daily = DailyRecorder()
    /// 滑动删词开始时的前台 App 和选区预览；松手时焦点不在它上面就不删，收起时不发取消选区的按键。
    private lazy var deleteTarget = DeleteTarget(
        frontPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        readSelectedText: { [weak self] done in
            guard let self else { done(nil); return }
            self.systemCandidates.readSelectedText(completion: done)
        })
    private let systemCandidates = SystemCandidates()
    private lazy var systemPrediction = try? ChinesePrediction.load()
    private var pinyinNotice: LexiconStartupNotice?
    /// 记住的常打句子，和个人词库放在同一个目录，单独一个文件。
    private let chineseMemory = ChineseMemory()
    private var chineseMemoryURL: URL?

    func applicationDidFinishLaunching(_ note: Notification) {
        let input: (languages: [Language], pinyinNotice: LexiconStartupNotice?)
        do {
            input = try Self.loadInputLanguages()
        } catch {
            NSLog("SwipeBoard: \(error)")
            showLexiconNotice(LexiconStartupNotice(language: .english, error: error))
            NSApp.terminate(nil)
            return
        }
        SettingsMigration.run()
        pinyinNotice = input.pinyinNotice
        controller = InputController(sink: EventTextSink(), languages: input.languages)
        controller.directBlocked = { [weak self] in
            IsSecureEventInputEnabled() || self?.focusSecure.value == true ||
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.SecurityAgent"
        }
        // 识别放到后台（每笔几十毫秒，放在主线程会让松手那一下掉帧），结果回主线程出字。
        let recognitionQueue = DispatchQueue(label: "SwipeBoard.Recognition", qos: .userInteractive)
        controller.runRecognition = { work, done in
            recognitionQueue.async {
                let info = work()
                DispatchQueue.main.async { done(info) }
            }
        }
        // 日常记录（菜单里打开，默认关）。测试平台运行时会临时接管这个回调。
        daily.attachDecoders(input.languages)
        controller.onEvent = { [weak self] e in
            guard let self, !self.controller.usingDirectChinese else { return }
            self.daily.handle(e)
        }
        let view = KeyboardView(controller: controller)
        let runPreview = view.runPreview
        var mayShowLivePreview = false
        view.runPreview = { [weak controller] work, done in
            guard let controller else { done(nil); return }
            runPreview(work, controller.guardLivePreview { result in
                mayShowLivePreview = result != nil
                done(result)
            })
        }
        controller.onClearSystemCandidates = { [weak self] in self?.systemCandidates.clear() }
        controller.onWordLearningContextInvalidated = { [weak view] in
            guard mayShowLivePreview else { return }
            mayShowLivePreview = false
            guard let view, view.bigScreen.liveTopOn else { return }
            // 撤下旧气泡，保留当前笔画和用户保存的实时首选设置。
            let options = view.bigScreen
            view.bigScreen.liveTop = false
            view.bigScreen = options
        }
        view.bigScreen = BigScreenOptions.load()
        // 普通模式和大屏模式各记一份大小和位置，面板按当前模式读。
        KeyboardPanel.Placement.bigScreen = view.bigScreen.enabled
        controller.onChange = { [weak view] in view?.needsDisplay = true }
        controller.onLanguageChange = { [weak self] lang in
            // 切换系统输入法在主线程上要 10–20 ms（接口只能在主线程调用），先让键盘画完新的语言标签，过一帧再切，
            // 卡的那一下屏幕上没有要变的东西，看不出来（2026-11-29 实测）。
            // 切换期间暂停输入队列：识别结果回来后排队执行的按键，要等输入法真正切过去再发。
            guard let self else { return }
            self.controller.suspendQueue()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in
                guard let self else { return }
                guard self.panel.isVisible else { self.controller.resumeQueue(); return }
                self.switchInputSource(to: lang.kind) { [weak self] in self?.controller.resumeQueue() }
            }
        }
        panel = KeyboardPanel(view: view)
        if UserDefaults.standard.bool(forKey: "directChinese") { directChineseEnabled = true }
        loadChineseMemory()
        panel.onPlacementChange = { [weak self] in self?.settings.model.refresh() }

        // 中文模式：每次输入后读系统拼音的候选，显示在键盘上；点了就选中。
        systemCandidates.onChange = { [weak view] titles in view?.systemCandidates = titles }
        systemCandidates.onCommitted = { [weak self] text in
            guard let self, let model = self.systemPrediction else { return }
            self.controller.showSystemPredictions(text, using: model)
        }
        systemCandidates.onLost = { [weak self] in self?.controller.loseSystemCommit() }
        systemCandidates.onSettled = { [weak view] in view?.finishSystemBarUpdate() }
        view.onStartInput = { [weak self, weak view] in
            view?.holdSystemBar()
            self?.systemCandidates.invalidateButtons()
        }
        view.afterInput = { [weak self] in
            guard let self else { return }
            if self.controller.language.kind == .pinyin && !self.controller.usingDirectChinese { self.systemCandidates.refreshSoon() } else { self.systemCandidates.clear() }
        }
        view.onPickSystem = { [weak self] i in self?.pickSystemCandidate(i) }
        view.onHide = { [weak self] in self?.hide() }
        // 语音输入键：触发听写工具。开始前断开输入上下文（听写插进去的字键盘不知道，不能再接着补空格、整词删除）。
        view.onDictation = { [weak self] in
            guard let self else { return }
            if !self.dictation.active { self.controller.breakContext() }
            self.dictation.toggle { [weak self] error in if let error { self?.showNotice(error) } }
        }
        dictation.onChange = { [weak view] on in view?.dictationActive = on }
        // 滑动删词的预览和目标 App（见 DeleteTarget）。
        deleteTarget.attach(to: view, controller: controller)

        // 在键盘外点鼠标（换光标位置、点输入法候选窗）后，不再接着之前的状态补空格或整词删除。
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            AXCount.event("click")
            self?.controller.breakContext()
            self?.refreshFocusSecure(.click)
        }
        setUpWordLearning()

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.toggle()
        }

        // 拖到屏幕左右边缘外：收起成贴边小图标；点图标展开。
        panel.onDock = { [weak self] edge, y, screen in
            // 甩出去的判断是延迟执行的：这期间用户已经用快捷键隐藏、或全屏把键盘藏起来了，就不再收起成图标。
            // （隐藏时 KeyboardPanel.cancelMove 已经作废了这一轮的判断，这里再兜一层。）
            guard let self, self.mode == .shown, !self.suppressedByFullscreen, self.panel.isVisible else { return }
            // 用判断收起时的屏幕：窗口已经恢复到拖动前的位置，跨屏甩出时 panel.screen 是起始屏。
            self.dockIcon.dock(on: edge, y: y, screen: screen ?? self.panel.screen)
            self.visibility.dock()
            self.apply()
        }
        dockIcon.onTap = { [weak self] in
            self?.visibility.userShow()
            self?.apply()
        }

        // 四指轻点触控板：开关键盘（用私有框架，加载失败就没有这个功能）。
        TrackpadGestures.shared.onFourFingerTap = { [weak self] in self?.toggle() }
        if let i = CommandLine.arguments.firstIndex(of: "--probe-gesture"), i + 1 < CommandLine.arguments.count {
            probeGesture(out: CommandLine.arguments[i + 1])   // 在 start 之前：第一次取设备也要记下来
        }
        TrackpadGestures.shared.start()

        // 前台 App 全屏时自动藏起来，退出全屏再恢复。
        fullscreen.onChange = { [weak self] full in
            guard let self else { return }
            self.suppressedByFullscreen = full && self.autoHideInFullscreen && self.mode != .hidden
            self.apply()
        }
        fullscreen.start()
        focusFollower.onFocus = { [weak self] _ in self?.focusMoved() }
        focusFollower.onBlur = { [weak self] in self?.focusLeft() }
        if ProcessInfo.processInfo.environment["SWIPEBOARD_FOCUSLOG"] != nil {
            focusFollower.onRead = { [weak self] f in
                self?.focusLog(String(format: "%.2f", ProcessInfo.processInfo.systemUptime) + " 焦点 \(f.role) 可输入 \(f.editable) 输入框 \(f.field.map { NSStringFromRect($0) } ?? "-")")
            }
        }
        // 焦点监听一直开着：密码框判断要知道焦点换了（如按 Tab 从普通输入框换到密码框）；
        // 只有打开“跟着输入框”时才弹出、挪动、隐藏键盘，也才让 Chrome、Electron 打开辅助功能支持。
        focusFollower.onAnyChange = { [weak self] same in self?.focusSecure.refresh(.focusChange, sameField: same) }
        focusFollower.enhanced = followFocus
        focusFollower.enabled = true
        setUpStatusItem()

        // 没有辅助功能权限（第一次运行）：打开设置窗口，权限放在最上面，说明用途、点按钮再弹系统授权。
        // 调试开关（--probe-*、--bench-* 等）运行时不打开，免得挡住测试。
        if !SettingsModel.isTrusted(), !CommandLine.arguments.contains(where: { $0.hasPrefix("--probe") || $0.hasPrefix("--bench") }) {
            openSettings()
        }
        if CommandLine.arguments.contains("--settings") { openSettings() }
        // 调试：--dump-menu <文件> 生成一遍菜单栏菜单，把每一项（含子菜单）的标题写进文件后退出（检查菜单文字）。
        if let i = CommandLine.arguments.firstIndex(of: "--dump-menu"), i + 1 < CommandLine.arguments.count, let menu = statusItem.menu {
            menuNeedsUpdate(menu)
            func dump(_ m: NSMenu, _ indent: String) -> String {
                m.items.map { item in
                    (item.isSeparatorItem ? indent + "—" : indent + item.title + (item.state == .on ? "  ✓" : ""))
                        + "\n" + (item.submenu.map { dump($0, indent + "    ") } ?? "")
                }.joined()
            }
            try? dump(menu, "").write(toFile: CommandLine.arguments[i + 1], atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }

        // 调试：SWIPEBOARD_APPEARANCE=light / dark 只强制本程序的外观（检查 D / A 主题，不改系统设置）。
        switch ProcessInfo.processInfo.environment["SWIPEBOARD_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        if CommandLine.arguments.contains("--show") { show() }
        if CommandLine.arguments.contains("--test-bench") { openTestBench() }
        // 调试：--probe-delete-preview 在 2 秒后按住退格往左滑 1.3 个键宽，停 4 秒再松手。
        // PROBE_UNDO_REDO=1：先把光标移到末尾（右移 PROBE_MOVE_END 格，默认 0），松手 1.5 秒后按撤销按钮，再过 2 秒按一次（重做），
        // 每步之后写标记文件 <PROBE_MARK>.N，方便脚本在每步之后读文字、截图。
        if CommandLine.arguments.contains("--probe-delete-preview") {
            let env = ProcessInfo.processInfo.environment
            let moveEnd = Int(env["PROBE_MOVE_END"] ?? "") ?? 0
            if moveEnd > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.controller.moveCursor(by: moveEnd) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                // PROBE_DELETE_KEYS=键宽：滑多远（默认 1.3，约 2 个词）。
                let keys = CGFloat(Double(env["PROBE_DELETE_KEYS"] ?? "") ?? 1.3)
                self?.panel.keyboardView.simulateBackspaceSlide(keys: keys, hold: 4)
            }
            if env["PROBE_UNDO_REDO"] != nil, let mark = env["PROBE_MARK"] {
                func touch(_ n: Int) { FileManager.default.createFile(atPath: "\(mark).\(n)", contents: nil) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 7.5) { touch(1) }   // 删完
                DispatchQueue.main.asyncAfter(deadline: .now() + 9) { [weak self] in self?.panel.keyboardView.pressUndoButton() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { touch(2) }    // 撤销完
                DispatchQueue.main.asyncAfter(deadline: .now() + 11.5) { [weak self] in self?.panel.keyboardView.pressUndoButton() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 12.5) { touch(3) }  // 重做完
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
        // 甩出去的判断和本机“三指拖移”设置有关：探针强制按“关”判断，只有标明“三指拖移”的项强制按“开”。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-native-drag"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            show()
            let saved = panel.placement
            var log = ""
            func state() -> String { "状态 \(mode)，键盘可见 \(panel.isVisible)，左边 \(Int(panel.frame.minX))" }
            func reset() { panel.setPlacement(saved); visibility.userShow(); apply() }
            /// 从横条中间按下，用 duration 秒拖动 dx，停 hold 秒再松手。在后台线程发事件，主线程空出来处理拖动。
            /// decel：最后这部分时间里速度线性降到 0（模拟真人停住）；0 表示匀速后突然停（像手指离开触控板）。
            func drag(dx: CGFloat, dy: CGFloat = 0, duration: Double, hold: Double, decel: Double = 0, grip: Bool = false, hideButton: Bool = false, then: @escaping () -> Void) {
                let f = panel.frame
                let h = NSScreen.screens[0].frame.height
                let start = CGPoint(x: grip ? f.maxX - 12 : hideButton ? f.minX + 12 : f.midX, y: h - (f.maxY - 6))
                // 走过的比例：先匀速，最后 decel 部分速度线性降到 0。
                let area = (1 - decel) + decel / 2
                func s(_ u: Double) -> CGFloat {
                    if u <= 1 - decel { return CGFloat(u / area) }
                    let x = u - (1 - decel)
                    return CGFloat(((1 - decel) + x - x * x / (2 * decel)) / area)
                }
                DispatchQueue.global().async {
                    func post(_ type: CGEventType, _ p: CGPoint) {
                        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    }
                    post(.mouseMoved, start); usleep(100_000)
                    post(.leftMouseDown, start); usleep(50_000)
                    let steps = max(2, Int(duration * 60))
                    for k in 1...steps {
                        let u = s(Double(k) / Double(steps))
                        post(.leftMouseDragged, CGPoint(x: start.x + dx * u, y: start.y + dy * u))
                        usleep(useconds_t(duration / Double(steps) * 1_000_000))
                    }
                    usleep(useconds_t(hold * 1_000_000))
                    post(.leftMouseUp, CGPoint(x: start.x + dx, y: start.y + dy))
                    usleep(400_000)
                    DispatchQueue.main.async(execute: then)
                }
            }
            /// 一项：next 在这项结束后调用。按顺序执行。
            typealias Step = (_ next: @escaping () -> Void) -> Void
            var steps: [Step] = []
            func runSteps(_ k: Int) {
                guard k < steps.count else { return }
                let step = steps[k]
                step { runSteps(k + 1) }
            }
            steps.append { [self] next in
                let x0 = Int(panel.frame.minX)
                drag(dx: -150, duration: 1.0, hold: 0.3) { [self] in
                    log += "1. 慢拖 150pt（1 秒）停 0.3 秒松手：原左边 \(x0)，\(state())（应为 shown、可见、左移约 150）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                drag(dx: -400, duration: 0.12, hold: 0) { [self] in
                    log += "2. 从中间往左快甩 400pt（0.12 秒），松手时还在动：\(state())（应为 docked）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                let x1 = Int(panel.frame.minX)
                drag(dx: -400, duration: 0.12, hold: 0.6) { [self] in
                    log += "2a. 从中间往左快甩 400pt（0.12 秒），停 0.6 秒才松手：原左边 \(x1)，\(state())（应为 shown、可见、左移约 400，贴边时停在屏幕左边）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                let x1 = Int(panel.frame.minX)
                drag(dx: 200, duration: 0.07, hold: 0.3) { [self] in
                    log += "2b. 快速往右挪 200pt（0.07 秒）中途停住，停 0.3 秒松手：原左边 \(x1)，\(state())（应为 shown、可见、右移约 200）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                let x1 = Int(panel.frame.minX)
                panel.threeFingerDragOverride = true
                drag(dx: 200, duration: 0.15, hold: 0.3, decel: 0.5) { [self] in
                    panel.threeFingerDragOverride = false
                    log += "2c. 三指拖移（强制按开判断）：快速往右挪 200pt（0.15 秒，后一半减速停住），停 0.3 秒松手：原左边 \(x1)，\(state())（应为 shown、可见、右移约 200）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                panel.threeFingerDragOverride = true
                drag(dx: -400, duration: 0.12, hold: 0.6) { [self] in
                    panel.threeFingerDragOverride = false
                    log += "2d. 三指拖移（强制按开判断）：从中间往左快甩 400pt（0.12 秒）后突然停（像手指离开），0.6 秒后才松手：\(state())（应为 docked）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                drag(dx: -(panel.frame.minX + panel.frame.width * 0.6), duration: 1.5, hold: 0.3) { [self] in
                    log += "3. 慢慢拖出左边缘：\(state())（应为 docked）\n"
                    reset(); next()
                }
            }
            steps.append { [self] next in
                let f0 = panel.frame
                // 沿对角线往左下拖 100 pt 宽：右上角应跟着鼠标，左下角不动。
                let ddy = 100 * f0.height / f0.width
                drag(dx: -100, dy: ddy, duration: 1.0, hold: Double(ProcessInfo.processInfo.environment["PROBE_RESIZE_HOLD"] ?? "") ?? 2.5, grip: true) { [self] in
                    let kv = panel.keyboardView
                    let f = panel.frame
                    // 手柄按下点在右上角往里 12 pt、往下 6 pt（drag 里的 grip 起点），松手时鼠标应在同样的相对位置。
                    let mouseX = f0.maxX - 12 - 100, mouseY = f0.maxY - 6 - ddy
                    log += "4. 沿对角线拖右上角缩小 100 pt 宽：宽 \(Int(f0.width)) → \(Int(f.width))（应少 100），"
                        + String(format: "右上角离鼠标 %.1f / %.1f pt（应约 12 / 6），左下角移动 %.1f / %.1f pt（应为 0），",
                                 f.maxX - mouseX, f.maxY - mouseY, f.minX - f0.minX, f.minY - f0.minY)
                        + "键盘视图 \(kv.frame.size) 填满容器 \(kv.frame == panel.contentView!.bounds)，不透明度 \(kv.alphaValue)，"
                        + "图层数 \(panel.contentView!.layer!.sublayers?.count ?? 0)（应为 1，快照已移除），保存的宽度比例 \(String(format: "%.3f", panel.placement.width))\n"
                    reset(); next()
                }
            }
            // 左上角隐藏按钮：按下移开再松手不收起；原地点一下收起（mode 变 hidden）。
            steps.append { [self] next in
                drag(dx: 0, dy: 80, duration: 0.3, hold: 0.1, hideButton: true) { [self] in
                    log += "5. 按住隐藏按钮往下移开再松手：\(state())（应为 shown、可见）\n"
                    next()
                }
            }
            steps.append { [self] next in
                drag(dx: 0, duration: 0.05, hold: 0.05, hideButton: true) { [self] in
                    log += "6. 点一下隐藏按钮：\(state())（应为 hidden、不可见）\n"
                    reset(); next()
                }
            }
            steps.append { [self] _ in
                panel.threeFingerDragOverride = nil
                try? log.write(toFile: out, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
            panel.threeFingerDragOverride = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { runSteps(0) }
        }
        // 调试：--probe-frames <结果文件> 在真实窗口里发真实鼠标事件：滑词、滑完马上点空格和标点、Shift、
        // 符号层、切换语言，同时用显示器刷新回调记下每一帧的时间，统计掉帧；另外记下出字顺序是否正确。
        // 前台要有一个空白文本框（如 TextEdit 新文档），字会打进去。环境变量 PROBE_BLOCK_MS=毫秒：每次滑动松手后
        // 故意让主线程卡这么久（反向验证：这时应该测出掉帧）。
        if #available(macOS 14, *), let i = CommandLine.arguments.firstIndex(of: "--probe-frames"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            show()
            let block = Double(ProcessInfo.processInfo.environment["PROBE_BLOCK_MS"] ?? "") ?? 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                let view = panel.keyboardView
                let frames = FrameRecorder()
                frames.start(on: view)
                var committed: [String] = []
                let savedOnEvent = controller.onEvent
                controller.onEvent = { e in
                    if case let .stroke(_, _, _, _, c) = e { committed.append(c ?? "-") }
                    savedOnEvent?(e)
                }
                func center(_ a: KeyAction, _ layer: Layer = .letters) -> CGPoint {
                    view.eventPoint(forUnit: KeyboardLayout.keys(for: layer).first { $0.action == a }!.center)!
                }
                func char(_ c: String) -> CGPoint { view.eventPoint(forUnit: KeyboardLayout.keys(for: .letters).first { $0.label == c }!.center)! }
                func path(_ w: String) -> [CGPoint] { SwipeRecognizer.keyPath(for: w).map { view.eventPoint(forUnit: $0)! } }
                let (space, shift, globe) = (center(.space), center(.shift), center(.globe))
                let (toSymbols, toLetters) = (center(.toggleLayer), center(.toggleLayer, .symbols))
                let period = char(".")
                let lock = NSLock()
                var marks: [(CFTimeInterval, String)] = []
                func mark(_ s: String) { lock.lock(); marks.append((CACurrentMediaTime(), s)); lock.unlock() }
                let rounds = 3
                DispatchQueue.global(qos: .userInitiated).async {
                    func post(_ type: CGEventType, _ p: CGPoint) {
                        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    }
                    func tap(_ p: CGPoint, _ name: String, after: Double = 0.15) {
                        mark(name); post(.mouseMoved, p); usleep(20_000)
                        post(.leftMouseDown, p); usleep(40_000); post(.leftMouseUp, p)
                        usleep(useconds_t(after * 1_000_000))
                    }
                    /// 按 120 Hz、每秒约 8 个键宽的速度滑过这些点。
                    func swipe(_ pts: [CGPoint], _ name: String) {
                        mark("滑 \(name)")
                        post(.mouseMoved, pts[0]); usleep(30_000)
                        post(.leftMouseDown, pts[0])
                        let step = max(1, Double(view.bounds.width) / 10.3 * 8 / 120)
                        for (a, b) in zip(pts, pts.dropFirst()) {
                            let n = max(1, Int((hypot(b.x - a.x, b.y - a.y) / step).rounded()))
                            for k in 1...n {
                                let t = CGFloat(k) / CGFloat(n)
                                post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                                usleep(8_333)
                            }
                        }
                        mark("松手 \(name)")
                        post(.leftMouseUp, pts.last!)
                        if block > 0 { DispatchQueue.main.async { usleep(useconds_t(block * 1000)) } }
                    }
                    usleep(300_000)
                    // PROBE_IDLE=1：不发任何事件，只记 12 秒（看没有操作时系统本身的掉帧）。
                    if ProcessInfo.processInfo.environment["PROBE_IDLE"] != nil { usleep(12_000_000) }
                    else { for _ in 0..<rounds {
                        // 滑完 10 ms 内就点空格 / 标点：这时识别多半还没完，检查排队顺序。
                        swipe(path("hello"), "hello"); usleep(10_000); tap(space, "空格")
                        swipe(path("world"), "world"); usleep(10_000); tap(period, "句号"); tap(space, "空格")
                        tap(shift, "Shift"); swipe(path("this"), "this"); usleep(10_000); tap(space, "空格", after: 0.3)
                        tap(toSymbols, "符号层", after: 0.3); tap(toLetters, "字母层", after: 0.3)
                        tap(globe, "切到中文", after: 0.8); tap(globe, "切回英文", after: 0.8)
                    } }
                    usleep(500_000)
                    DispatchQueue.main.async { [self] in
                        frames.stop()
                        controller.onEvent = savedOnEvent
                        lock.lock(); let ms = marks; lock.unlock()
                        var expected = ""
                        for r in 0..<rounds where committed.count >= 3 * (r + 1) {
                            let w = committed[(3 * r)..<(3 * r + 3)].map { $0 }
                            expected += "\(w[0]) \(w[1]). \(w[2]) "
                        }
                        var log = "键盘 \(Int(panel.frame.width))×\(Int(panel.frame.height)) pt，缩放 \(panel.backingScaleFactor)，"
                            + "故意卡顿 \(block) ms\n" + frames.report(marks: ms)
                        log += "识别出的词：\(committed)\n应打出的文字：\(expected.debugDescription)\n"
                        try? log.write(toFile: out, atomically: true, encoding: .utf8)
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        // 调试：--probe-big <标记文件> 检查大屏模式（要先在菜单或设置里打开）：启动 2 秒后鼠标停在 g 上（浮起），
        // 写标记“hover”；2 秒后按住从 w 滑向 t，途中停住，写“swipe”（实时首选气泡）；再 2 秒后松手，写“done”。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-big"), i + 1 < CommandLine.arguments.count {
            let marker = CommandLine.arguments[i + 1]
            show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                let view = panel.keyboardView
                func pt(_ c: String) -> CGPoint { view.eventPoint(forUnit: KeyboardLayout.keys(for: .letters).first { $0.label == c }!.center)! }
                func mark(_ s: String) { try? s.write(toFile: marker, atomically: true, encoding: .utf8) }
                let g = pt("g"), w = pt("w"), e = pt("e"), a = pt("a"), t = pt("t")
                DispatchQueue.global().async {
                    func post(_ type: CGEventType, _ p: CGPoint) {
                        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    }
                    func glide(_ type: CGEventType, _ a: CGPoint, _ b: CGPoint) {
                        for k in 1...20 { post(type, CGPoint(x: a.x + (b.x - a.x) * CGFloat(k) / 20, y: a.y + (b.y - a.y) * CGFloat(k) / 20)); usleep(10_000) }
                    }
                    glide(.mouseMoved, CGPoint(x: g.x - 120, y: g.y), g)
                    usleep(500_000); mark("hover"); usleep(2_000_000)
                    post(.mouseMoved, w); usleep(50_000); post(.leftMouseDown, w)
                    glide(.leftMouseDragged, w, e); glide(.leftMouseDragged, e, a); glide(.leftMouseDragged, a, t)
                    usleep(600_000); mark("swipe"); usleep(2_000_000)
                    post(.leftMouseUp, t)
                    usleep(500_000); mark("done")
                }
            }
        }
        // 调试：--probe-wispr <文件> 读 Wispr Flow 配置里“免手持”的快捷键，启动 2 秒后模拟按一次（开始），
        // 再过 PROBE_TALK 秒（默认 6）按一次（结束），过 3 秒写结果后退出。开始后写标记 <文件>.mark。会开麦克风。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-wispr"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            let talk = Double(ProcessInfo.processInfo.environment["PROBE_TALK"] ?? "") ?? 6
            var log = "快捷键：\(WisprShortcut.handsFree().map { "\($0)" } ?? "没找到")\n"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                log += "按下（开始）：\(WisprShortcut.press())\n"
                FileManager.default.createFile(atPath: out + ".mark", contents: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + talk) {
                    log += "按下（结束）：\(WisprShortcut.press())\n"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        try? log.write(toFile: out, atomically: true, encoding: .utf8)
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        // 调试：--probe-hold <键> 显示键盘 1.5 秒后按住这个键不松开（看真实窗口里按下、弹出放大字母的样子，截图量颜色用）。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-hold"), i + 1 < CommandLine.arguments.count {
            let label = CommandLine.arguments[i + 1]
            show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in panel.keyboardView.pressForSnapshot(label) }
        }
        // 调试：--probe-focus <文件> 启动后（PROBE_DELAY 秒，默认 2）读前台 App 获得焦点的输入框和光标位置，写进文件，
        // 并在屏幕上把读到的位置画出来（红框是输入框，蓝框是光标）3 秒，方便截图对照；画好后写标记文件 <文件>.mark。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-focus"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            let delay = Double(ProcessInfo.processInfo.environment["PROBE_DELAY"] ?? "") ?? 2
            if let front = NSWorkspace.shared.frontmostApplication { FocusReader.enableAccessibility(for: front) }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let front = NSWorkspace.shared.frontmostApplication
                var text = "前台：\(front?.localizedName ?? "?") \(front?.bundleIdentifier ?? "")\n"
                var marks: [NSWindow] = []
                if let front, let (f, legacy) = FocusReader.focused(pid: front.processIdentifier) {
                    text += "角色 \(f.role)，可输入 \(f.editable)\n输入框 \(f.field.map { NSStringFromRect($0) } ?? "读不到")\n光标 \(f.caret.map { NSStringFromRect($0) } ?? "读不到")\n"
                    // 批量读和以前一个个读的结果对照（两次读之间光标、输入框可能刚好变了，不一致时再跑一次确认）。
                    text += "和以前的读法一致 \(f == legacy)\n"
                    if f != legacy {
                        text += "以前的读法：角色 \(legacy.role)，可输入 \(legacy.editable)，输入框 \(legacy.field.map { NSStringFromRect($0) } ?? "读不到")，"
                            + "光标 \(legacy.caret.map { NSStringFromRect($0) } ?? "读不到")\n"
                    }
                    for (r, c) in [(f.field, NSColor.systemRed), (f.caret, NSColor.systemBlue)] {
                        guard let r else { continue }
                        let w = NSWindow(contentRect: r.insetBy(dx: -3, dy: -3), styleMask: .borderless, backing: .buffered, defer: false)
                        w.isOpaque = false; w.backgroundColor = .clear; w.level = .statusBar; w.ignoresMouseEvents = true
                        let v = NSView(); v.wantsLayer = true
                        v.layer?.borderColor = c.cgColor; v.layer?.borderWidth = 3
                        w.contentView = v; w.orderFrontRegardless(); marks.append(w)
                    }
                } else {
                    text += "读不到获得焦点的元素\n"
                }
                try? text.write(toFile: out, atomically: true, encoding: .utf8)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { FileManager.default.createFile(atPath: out + ".mark", contents: nil) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { _ = marks; NSApp.terminate(nil) }
            }
        }
        // 调试：--probe-ax-count <文件> 数后台的跨进程辅助功能调用（见 AXCount），每 2 秒把累计结果写进文件，
        // PROBE_SECONDS 秒（默认 60）后写最后一次并退出。不显示键盘、不发按键，只照常运行、数数。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-ax-count"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            let seconds = Double(ProcessInfo.processInfo.environment["PROBE_SECONDS"] ?? "") ?? 60
            let start = ProcessInfo.processInfo.systemUptime
            var visibleTicks = 0, ticks = 0
            func write() {
                let extra = "跟着输入框 \(followFocus)，键盘可见的采样 \(visibleTicks)/\(ticks)（每 0.5 秒一次）\n"
                let text = AXCount.report(elapsed: ProcessInfo.processInfo.systemUptime - start, extra: extra)
                try? text.write(toFile: out, atomically: true, encoding: .utf8)
            }
            write()
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
                guard let self else { return }
                ticks += 1
                if self.panel.isVisible { visibleTicks += 1 }
                if ticks % 4 == 0 { write() }
                if ProcessInfo.processInfo.systemUptime - start >= seconds {
                    t.invalidate(); write(); NSApp.terminate(nil)
                }
            }
        }
        // 调试：--probe-dictation-menu <文件> 启动 2 秒后，在前台 App 的菜单里找“开始听写”，写下找到的菜单项（不按，不开麦克风）。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-dictation-menu"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let front = NSWorkspace.shared.frontmostApplication
                let text = "前台：\(front?.localizedName ?? "?") \(front?.bundleIdentifier ?? "")\n"
                    + (front.map { Dictation.describeDictationMenu(pid: $0.processIdentifier) } ?? "")
                try? text.write(toFile: out, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
        // 调试：--probe-dictation-press <文件> 启动 2 秒后按一次语音输入（会开麦克风），3 秒后再按一次，记下结果。
        // 第一次按下后写标记文件 <文件>.mark，方便截图。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-dictation-press"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            var log = "引擎 \(dictation.engine.rawValue)\n"
            // PROBE_ACTIVE=1：当作已经在听写（第一次按就是停止）。
            if ProcessInfo.processInfo.environment["PROBE_ACTIVE"] != nil { dictation.assumeActive() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                log += "前台 \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")\n"
                dictation.toggle { err in
                    log += "第一次：错误=\(err ?? "无") 结果码=\(Dictation.lastPressResult) 听写中=\(self.dictation.active)\n"
                    try? "pressed1".write(toFile: out + ".mark", atomically: true, encoding: .utf8)
                    // PROBE_ONCE=1：只按一次（比如用来停掉正在进行的听写）。
                    if ProcessInfo.processInfo.environment["PROBE_ONCE"] != nil {
                        try? log.write(toFile: out, atomically: true, encoding: .utf8)
                        NSApp.terminate(nil)
                        return
                    }
                    // PROBE_TALK=秒：两次之间等多久（默认 3）。
                    let talk = Double(ProcessInfo.processInfo.environment["PROBE_TALK"] ?? "") ?? 3
                    DispatchQueue.main.asyncAfter(deadline: .now() + talk) {
                        log += "\(talk) 秒后前台 \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")\n"
                        self.dictation.toggle { err in
                            log += "第二次：错误=\(err ?? "无") 结果码=\(Dictation.lastPressResult) 听写中=\(self.dictation.active)\n"
                            try? log.write(toFile: out, atomically: true, encoding: .utf8)
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
        // 调试：--probe-theme 启动 2 秒后把本程序的外观从深色换成浅色（模拟系统外观在运行中切换），用来截图检查主题跟着换。
        if CommandLine.arguments.contains("--probe-theme") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
            show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.appearance = NSAppearance(named: .aqua) }
        }
        // 调试：--probe-press [键] 启动 2 秒后用真实鼠标事件按住这个键（默认 g）3 秒再松开，用来截图检查按下的样子。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-press") {
            let label = i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : "g"
            show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                guard let key = KeyboardLayout.keys(for: .letters).first(where: { $0.label == label }),
                      let p = panel.keyboardView.eventPoint(forUnit: key.center) else { return }
                func post(_ t: CGEventType) { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
                post(.mouseMoved); post(.leftMouseDown)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { post(.leftMouseUp) }
            }
        }
        // 调试：--probe-fullscreen <结果文件> 用本程序的辅助功能权限把前台 App 的焦点窗口设成全屏、再退出，
        // 记下键盘有没有自动隐藏和恢复。前台要有一个普通窗口（如 TextEdit）。
        if let i = CommandLine.arguments.firstIndex(of: "--probe-fullscreen"), i + 1 < CommandLine.arguments.count {
            let out = CommandLine.arguments[i + 1]
            show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                var log = ""
                guard let front = NSWorkspace.shared.frontmostApplication else { return }
                let app = AXUIElementCreateApplication(front.processIdentifier)
                var w: CFTypeRef?
                AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &w)
                guard let win = w else {
                    try? "前台 \(front.localizedName ?? "?") 没有焦点窗口\n".write(toFile: out, atomically: true, encoding: .utf8)
                    NSApp.terminate(nil); return
                }
                func set(_ on: Bool) -> AXError { AXUIElementSetAttributeValue(win as! AXUIElement, "AXFullScreen" as CFString, on as CFBoolean) }
                log += "前台：\(front.localizedName ?? "?")；开始时键盘可见 \(panel.isVisible)\n"
                log += "设为全屏：\(set(true).rawValue)\n"
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [self] in
                    log += "全屏 4 秒后：键盘可见 \(panel.isVisible)，因全屏隐藏 \(suppressedByFullscreen)（应为 false、true）\n"
                    log += "退出全屏：\(set(false).rawValue)\n"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [self] in
                        log += "退出 4 秒后：键盘可见 \(panel.isVisible)，因全屏隐藏 \(suppressedByFullscreen)（应为 true、false）\n"
                        try? log.write(toFile: out, atomically: true, encoding: .utf8)
                        NSApp.terminate(nil)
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
            if let d = try? Lexicon.loadDecoder(named: "words-en") {
                rare = (0..<d.unitCount).dropFirst(30000).lazy.map { d.unit(at: $0).text }.first { $0.count >= 6 } ?? "?"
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
        (try? loadInputLanguages().languages) ?? []
    }

    private static func loadInputLanguages() throws -> (languages: [Language], pinyinNotice: LexiconStartupNotice?) {
        let en = try Lexicon.loadDecoder(named: "words-en")
        do { try Lexicon.installBigrams(named: "bigrams-en", into: en) }
        catch Lexicon.ResourceError.missing { }
        catch { NSLog("SwipeBoard: \(error)") }
        var langs = [Language(label: "EN", kind: .english, recognizer: en)]
        var notice: LexiconStartupNotice?
        if InputSourceGuard.pinyinAvailable {
            do {
                let zh = try Lexicon.loadDecoder(named: "pinyin-zh")
                langs.append(Language(label: "中", kind: .pinyin, recognizer: zh))
            } catch {
                NSLog("SwipeBoard: \(error)")
                notice = LexiconStartupNotice(language: .pinyin, error: error)
            }
        }
        return (langs, notice)
    }

    private func showLexiconNotice(_ notice: LexiconStartupNotice) {
        let alert = NSAlert()
        alert.messageText = tr(notice.title.zh, notice.title.en)
        alert.informativeText = tr(notice.recovery.zh, notice.recovery.en)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func showPinyinNotice() {
        if let pinyinNotice { showLexiconNotice(pinyinNotice) }
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "SwipeBoard")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    /// 调试：--probe-gesture <文件>。启动 3 秒后写一行设备数和帧数（格式不变）。
    /// PROBE_GESTURE_WATCH=秒：之后接着每秒追加一行（设备数、系统登记数、每块设备这一秒的帧数），
    /// 每次重取设备也追加一行（原因、列表里几个、启动了几个、要不要重试），记满这么多秒为止。用来看重连、唤醒后的恢复。
    private func probeGesture(out: String) {
        let g = TrackpadGestures.shared
        let watch = Double(ProcessInfo.processInfo.environment["PROBE_GESTURE_WATCH"] ?? "").flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        let t0 = Date()
        var lines: [String] = []
        var headerWritten = false
        func stamp() -> String { String(format: "t=%.1f", Date().timeIntervalSince(t0)) }
        func flush() {
            guard headerWritten else { return }
            try? (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
        if watch > 0 {
            g.trackDeviceFrames(true)
            g.log = { lines.append("\(stamp()) \($0)"); flush() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            lines.insert("available=\(self.gestureAvailable) devices=\(g.deviceCount) frames=\(g.frameCount)", at: 0)
            headerWritten = true
            flush()
            guard watch > 0 else { return }
            _ = g.takeDeviceFrames()   // 之后每行只算这一秒的帧
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
                lines.append("\(stamp()) devices=\(g.deviceCount) services=\(g.serviceCount) frames=\(g.takeDeviceFrames())")
                flush()
                if Date().timeIntervalSince(t0) >= watch { timer.invalidate(); g.log = nil; g.trackDeviceFrames(false) }
            }
        }
    }

    /// 快捷键、四指轻点、菜单：显示 ↔ 隐藏；收起状态下展开；全屏被藏起来时也直接显示（用户主动要用）。
    /// 主动隐藏后不再自动弹出、贴边小图标照样弹出等规则见 KeyboardVisibility。
    @objc func toggle() {
        visibility.userToggle(forceShow: suppressedByFullscreen)
        suppressedByFullscreen = false
        apply()
    }

    func show() {
        visibility.userShow()
        suppressedByFullscreen = false
        apply()
    }

    /// 键盘上的隐藏按钮。
    func hide() {
        visibility.userHide()
        apply()
    }

    /// 跟着输入框：焦点离开输入框 0.4 秒后还没回到输入框，就隐藏键盘（焦点在地址栏和下拉建议之间这类一闪而过的不算）。
    /// 只在之前焦点在输入框里时才会触发：手动呼出键盘、当时不在输入框里的，不会被藏。收起成小图标、全屏藏起来时不动。
    private var blurWork: DispatchWorkItem?
    private func focusLeft() {
        blurWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.followFocus, self.mode == .shown, !self.focusFollower.editableFocus else { return }
            // 正按着鼠标（滑动、拖动键盘中）：等松开再说。
            if NSEvent.pressedMouseButtons != 0 { self.focusLeft(); return }
            // 从贴边小图标自动弹出来的回到小图标，其余隐藏（不算用户主动隐藏）。
            if self.visibility.focusLeft() {
                self.focusLog(self.mode == .docked ? "离开输入框，回到贴边小图标" : "离开输入框，隐藏")
                self.apply()
            }
        }
        blurWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func focusLog(_ line: String) {
        guard let path = ProcessInfo.processInfo.environment["SWIPEBOARD_FOCUSLOG"] else { return }
        let text = line + "\n"
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
        else { try? text.write(toFile: path, atomically: true, encoding: .utf8) }
    }

    /// 跟着输入框：焦点换到新的输入框。键盘隐藏着或收成小图标就弹出来，显示着就挪过去；
    /// 用户主动隐藏过（hiddenByUser）、全屏藏起来时不动。
    private func focusMoved() {
        // 从密码框直接换到普通输入框时，键盘可能一直开着，不会再走显示流程。
        if inputSourceDeferred, panel.isVisible { switchInputSource(to: controller.language.kind) }
        // 读不到该躲开的位置（如 Chrome 报的整个网页区域）：不弹出也不挪，免得键盘跳回平常的位置再跳回来。
        blurWork?.cancel()
        guard followFocus, !suppressedByFullscreen, let f = focusFollower.current,
              f.target(in: (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero) != nil else { return }
        controller.breakContext()
        switch mode {
        case .hidden, .docked:
            // 用户主动隐藏过的不弹；前台 App 全屏时不弹（全屏检测只在状态变化时通知，隐藏着时没有记下“被全屏藏起来”）。
            if visibility.focusEntered(fullscreenBlocks: autoHideInFullscreen && fullscreen.isFullscreen) { apply() }
            else if visibility.hiddenByUser { focusLog("用户主动隐藏过，不自动弹出") }
        case .shown:
            // 还是同一个输入框（位置没变）、键盘也没盖住它：不挪。打拼音时输入框和光标会变、有的 App 还会重发焦点通知，
            // 每次都重摆的话键盘会跳。
            if let f = focusFollower.current {
                let vf = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero
                let sameField = placedField.flatMap { a in f.field.map { b in
                    abs(a.minX - b.minX) < 4 && abs(a.minY - b.minY) < 4 && abs(a.width - b.width) < 4 } } ?? false
                let covered = f.target(in: vf).map { panel.frame.intersects($0) } ?? false
                if !sameField || covered { panel.placeNear(f); placedField = f.field }
            }
        }
        // 调试：SWIPEBOARD_FOCUSLOG=文件 记下每次焦点变化后键盘的位置，和有没有盖住光标 / 输入框。
        if let path = ProcessInfo.processInfo.environment["SWIPEBOARD_FOCUSLOG"], let f = focusFollower.current {
            let t = f.target(in: panel.screen?.visibleFrame ?? .zero)
            _ = path
            focusLog("\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") \(f.role) 光标 \(f.caret.map { NSStringFromRect($0) } ?? "-") "
                + "输入框 \(f.field.map { NSStringFromRect($0) } ?? "-") 键盘 \(NSStringFromRect(panel.frame)) 可见 \(panel.isVisible) "
                + "盖住 \(t.map { panel.frame.intersects($0) } ?? false)")
        }
    }

    /// 按 mode 和全屏状态决定键盘、小图标显示哪个。
    private func apply() {
        let wantKeyboard = mode == .shown && !suppressedByFullscreen
        let wantIcon = mode == .docked && !suppressedByFullscreen
        if wantKeyboard && !panel.isVisible {
            controller.reset()
            switchInputSource(to: controller.language.kind)
            panel.keyboardView.prepareToShow()
            refreshFocusSecure(.keyboardShown)   // 窗口还没出来（isVisible 还是 false），所以单独标明要读
            panel.placeOnCurrentScreen()
            if followFocus, let f = focusFollower.current { panel.placeNear(f); placedField = f.field }
            panel.orderFrontRegardless()
        } else if !wantKeyboard && panel.isVisible {
            panel.orderOut(nil)
            panel.keyboardView.releaseForHide()
            dictation.forget()
            systemCandidates.clear()
            controller.reset()
            inputSource.restore()
            daily.flush()
            saveLearnedWords()
        }
        if wantIcon { dockIcon.orderFrontRegardless() } else { dockIcon.orderOut(nil) }
    }

    /// 切换系统输入法。
    ///
    /// macOS 的已知问题：后台程序切到中日韩输入法后，前台 App 要重新获得焦点才生效，
    /// 在那之前打的字还按英文处理（2026-11-27 在 TextEdit 里复现过）。所以切到拼音后，
    /// 让本程序短暂激活一下，再把焦点还给原来的 App。
    /// done 在切换完成（切到拼音时焦点也还回原来的 App）后调用。
    private func switchInputSource(to kind: Language.Kind, done: (() -> Void)? = nil) {
        // 密码框由系统管理输入源。授权窗刚出现时安全输入可能还没开启，也不要激活自己。
        inputSourceDeferred = IsSecureEventInputEnabled()
            || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.SecurityAgent"
        guard !inputSourceDeferred else { done?(); return }
        // 直选发 Unicode，用字母输入源，避免中文输入法把键事件当成拼音。
        let kind: Language.Kind = controller.directChinese != nil && kind == .pinyin ? .english : kind
        guard inputSource.activate(for: kind) else { NSSound.beep(); done?(); return }
        guard kind == .pinyin,
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { done?(); return }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            front.activate()
            // 等焦点真正回去再继续发键（activate 是异步的）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { done?() }
        }
    }

    /// 候选按钮失效时不补按数字，避免把数字送到新的输入位置。
    private func pickSystemCandidate(_ i: Int) {
        guard !controller.usingDirectChinese, !controller.isRecognizing, !controller.suppressOutput, controller.language.kind == .pinyin else { return }
        guard systemCandidates.current?.titles.indices.contains(i) == true else { return }
        panel.keyboardView.holdSystemBar()
        systemCandidates.pick(i, completion: controller.systemCandidateSelection())
    }

    /// 大屏模式的选项（菜单、设置窗口都改这里）：保存、换成这个模式的大小和位置、通知键盘。
    var bigScreen: BigScreenOptions {
        get { panel.keyboardView.bigScreen }
        set {
            newValue.save()
            panel.switchPlacement(bigScreen: newValue.enabled)
            panel.keyboardView.bigScreen = newValue
            settings.model.refresh()
        }
    }

    @objc func toggleBigScreen(_ sender: NSMenuItem) {
        bigScreen.enabled.toggle()
    }

    /// 当前模式下键盘宽度占屏幕宽度的比例。
    var keyboardWidth: Double {
        get { panel.placement.width }
        set {
            var p = panel.placement
            p.width = newValue
            panel.setPlacement(p)
            settings.model.refresh()
        }
    }

    @objc func pickSize(_ sender: NSMenuItem) {
        keyboardWidth = KeyboardPanel.Placement.presets[sender.tag]
    }

    var dailyEnabled: Bool {
        get { daily.enabled }
        set { daily.enabled = newValue }
    }

    @objc func openSettings() { settings.open() }

    var dictationEngine: Dictation.Engine {
        get { dictation.engine }
        set { dictation.engine = newValue; settings.model.refresh() }
    }

    /// 在候选栏短暂显示一句提示（3 秒后消失）。
    private func showNotice(_ text: String) {
        NSSound.beep()
        noticeSerial += 1
        let n = noticeSerial
        panel.keyboardView.notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, n == self.noticeSerial else { return }
            self.panel.keyboardView.notice = nil
        }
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
        panel.setPlacement(KeyboardPanel.Placement.standard)
        settings.model.refresh()
    }

    @objc func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

extension AppDelegate: NSMenuDelegate {
    // 每次打开菜单时重建，权限状态保持最新。

    @objc func openDailyFolder() {
        daily.flush(wait: true)
        try? FileManager.default.createDirectory(at: DailyRecorder.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(DailyRecorder.directory)
    }

    @objc func deleteDaily() {
        let alert = NSAlert()
        alert.messageText = tr("删除全部日常记录？", "Delete all everyday recordings?")
        alert.informativeText = tr("本机记下的 \(DailyRecorder.count()) 笔日常滑动会被删除，不能恢复。已经整理进评测数据仓库的不受影响。",
                                   "The \(DailyRecorder.count()) swipes recorded on this Mac will be deleted. This can't be undone. Recordings already moved into the evaluation data repository are not affected.")
        alert.addButton(withTitle: tr("删除", "Delete"))
        alert.addButton(withTitle: tr("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { daily.deleteAll() }
        settings.model.refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard controller != nil else { return }
        daily.flush(wait: true)
        saveLearnedWords(wait: true)
    }

    var directChineseEnabled: Bool {
        get { controller.directChinese != nil }
        set {
            guard newValue != directChineseEnabled else { return }
            guard testBench?.isRunning != true else {
                showNotice(tr("请先结束测试", "Finish the test first"))
                return
            }
            do {
                let engine = newValue ? try DirectChinese.load() : nil
                var fallback: Language?
                if newValue && !controller.languages.contains(where: { $0.kind == .pinyin }) {
                    let decoder = try Lexicon.loadDecoder(named: "pinyin-zh")
                    fallback = Language(label: "中", kind: .pinyin, recognizer: decoder)
                }
                let updateSource = controller.language.kind == .pinyin && panel.isVisible
                systemCandidates.clear()
                controller.setDirectChinese(engine, fallback: fallback)
                UserDefaults.standard.set(newValue, forKey: "directChinese")
                if updateSource { controller.onLanguageChange?(controller.language) }
            } catch {
                NSLog("SwipeBoard: \(error)")
                showNotice(tr("独立中文词表不可用", "Independent Chinese dictionaries unavailable"))
            }
        }
    }

    // MARK: - 记住常打的句子

    /// 读坏了就不再写回，留着原文件。
    private func loadChineseMemory() {
        controller.chineseMemory = chineseMemory
        chineseMemory.paused = { [weak self] in self?.testBench?.isRunning == true }
        guard let url = learnedWordsURL?.deletingLastPathComponent().appendingPathComponent("zh-phrases.json") else { return }
        do {
            try chineseMemory.load(from: url)
            chineseMemoryURL = url
        } catch { NSLog("SwipeBoard: 读不到记住的句子，本次不写回：\(error)") }
    }

    private func saveChineseMemory() {
        guard let chineseMemoryURL else { return }
        do { try chineseMemory.save(to: chineseMemoryURL) } catch { NSLog("SwipeBoard: 记住的句子保存失败：\(error)") }
    }

    @objc private func toggleChineseMemory() {
        chineseMemory.enabled.toggle()
        saveChineseMemory()
        controller.refreshChinesePredictions()
    }

    @objc private func forgetChinesePhrase(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        chineseMemory.forget(text)
        controller.discardChinesePhrase()
        saveChineseMemory()
        controller.refreshChinesePredictions()
    }

    @objc private func forgetAllChinesePhrases() {
        chineseMemory.clear()
        controller.discardChinesePhrase()
        saveChineseMemory()
        controller.refreshChinesePredictions()
    }

    /// 菜单里的“常打的句子”：开关，和记住了哪些。关掉“自动学习用词”时不记也不提示，这里只能看和删。
    private func chineseMemoryItem() -> NSMenuItem {
        let menu = NSMenu()
        let toggle = NSMenuItem(title: tr("记住常打的句子", "Remember Frequent Phrases"), action: wordLearning ? #selector(toggleChineseMemory) : nil, keyEquivalent: "")
        toggle.target = self
        toggle.state = wordLearning && chineseMemory.enabled ? .on : .off
        menu.addItem(toggle)
        let phrases = chineseMemory.top(15)
        if !phrases.isEmpty {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: tr("已记住 \(chineseMemory.phrases.count) 句，点一句就忘掉它", "\(chineseMemory.phrases.count) remembered. Click one to forget it"), action: nil, keyEquivalent: ""))
            for p in phrases {
                let item = NSMenuItem(title: "\(p.text)　×\(p.count)", action: #selector(forgetChinesePhrase(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = p.text
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let all = NSMenuItem(title: tr("全部忘掉", "Forget All"), action: #selector(forgetAllChinesePhrases), keyEquivalent: "")
            all.target = self
            menu.addItem(all)
        }
        let item = NSMenuItem(title: tr("常打的句子", "Frequent Phrases"), action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    // MARK: - 学习用词

    /// 自动学习用词（设置里可关，默认开）：从点候选、重滑、手打改正、选系统候选里学用户常用的词，提高它们的排序。
    /// 只存在本机（`~/Library/Application Support/SwipeBoard/learning/` 的 words.json 和 zh-phrases.json）。密码框里不学也不用。
    var wordLearning: Bool {
        get { UserDefaults.standard.object(forKey: "wordLearning") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "wordLearning")
            controller.discardChinesePhrase()
            controller.breakContext()
        }
    }
    var learnedWordCount: Int { controller.learnedWordCount + chineseMemory.phrases.count }

    private func setUpWordLearning() {
        configureFocusSecure()
        if let learnedWordsURL {
            do { try controller.loadLearnedWords(from: learnedWordsURL) } catch {
                learnedWordsReadOnly = true
                NSLog("SwipeBoard: 读不到个人词库，本次不写回：\(error)")
            }
        }
        let learningAvailable = learnedWordsURL != nil
        controller.wordLearningIsSecure = { [weak self] in
            guard let self, self.wordLearning, learningAvailable else { return true }
            if IsSecureEventInputEnabled() { return true }
            return self.focusSecure.value
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            AXCount.event("appActivated")
            self.refreshFocusSecure(.appActivated)
            // 换到别的 App：之前的上下文（补空格、整词删除、撤销 / 重做删词）都是对旧 App 的，作废，
            // 否则点“重做”会给新 App 发 ⌘⇧Z。本程序自己被激活（切拼音时短暂激活）不算。
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                if let last = self.lastFrontPID, last != app.processIdentifier { self.controller.breakContext() }
                self.lastFrontPID = app.processIdentifier
            }
        }
        refreshFocusSecure(.startup)
    }

    private func refreshFocusSecure(_ trigger: FocusSecureTracker.Trigger) { focusSecure.refresh(trigger) }

    /// 在 setUpWordLearning 开头调用（启动时其他回调都还没接上，之前不会有人调用 refreshFocusSecure）。
    private func configureFocusSecure() {
        focusSecure.keyboardVisible = { [weak self] in self?.panel.isVisible ?? false }
        focusSecure.frontPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        focusSecure.onConfirmed = { [weak self] in self?.controller.refreshChinesePredictions() }
        focusSecure.onInvalidate = { [weak self] same in self?.controller.invalidateWordLearningContext(sameField: same) }
        focusSecure.query = { [learningQueue] pid, done in
            learningQueue.async {
                let secure = DailyRecorder.focusedIsSecure(pid: pid, site: "secure.learning")
                DispatchQueue.main.async { done(secure) }
            }
        }
    }

    private func saveLearnedWords(wait: Bool = false) {
        saveChineseMemory()
        guard !learnedWordsReadOnly, let url = learnedWordsURL else { return }
        let save = { [controller] in
            do { try controller?.saveLearnedWords(to: url) } catch { NSLog("SwipeBoard: 个人词库保存失败：\(error)") }
        }
        if wait { learningQueue.sync(execute: save) } else { learningQueue.async(execute: save) }
    }

    @objc func clearLearnedWords() {
        let alert = NSAlert()
        alert.messageText = tr("清除学到的词和句子？", "Clear learned words and phrases?")
        alert.informativeText = tr("键盘从你的输入里学到的 \(learnedWordCount) 个词和句子会被清除，排序回到默认。",
                                   "The \(learnedWordCount) words and phrases the keyboard learned from your typing will be cleared and suggestions go back to the defaults.")
        alert.addButton(withTitle: tr("清除", "Clear"))
        alert.addButton(withTitle: tr("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            controller.clearLearnedWords()
            chineseMemory.clear()
            saveLearnedWords()
        }
        settings.model.refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let toggleItem = NSMenuItem(title: mode == .shown && !suppressedByFullscreen ? tr("隐藏键盘", "Hide Keyboard") : tr("显示键盘", "Show Keyboard"),
                                    action: #selector(toggle), keyEquivalent: " ")
        toggleItem.keyEquivalentModifierMask = [.control, .option]
        toggleItem.target = self
        menu.addItem(toggleItem)
        // 常用的留在菜单里，其他设置在设置窗口（2026-11-29 起）。
        let bigItem = NSMenuItem(title: tr("大屏模式", "Big-Screen Mode"), action: #selector(toggleBigScreen(_:)), keyEquivalent: "")
        bigItem.target = self
        bigItem.state = bigScreen.enabled ? .on : .off
        menu.addItem(bigItem)

        let sizeItem = NSMenuItem(title: tr("大小", "Size"), action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let current = panel.placement.width
        for (i, preset) in KeyboardPanel.Placement.presets.enumerated() {
            let def = abs(KeyboardPanel.Placement.standard.width - preset) < 0.001 ? tr("（默认）", " (default)") : ""
            let item = NSMenuItem(title: tr("屏幕宽度 \(Int((preset * 100).rounded()))%", "\(Int((preset * 100).rounded()))% of Screen Width") + def, action: #selector(pickSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = abs(current - preset) < 0.01 ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeMenu.addItem(.separator())
        let resetItem = NSMenuItem(title: tr("恢复默认大小和位置", "Reset Size and Position"), action: #selector(resetPlacement), keyEquivalent: "")
        resetItem.target = self
        sizeMenu.addItem(resetItem)
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)
        if controller.languages.contains(where: { $0.kind == .pinyin }) { menu.addItem(chineseMemoryItem()) }

        menu.addItem(.separator())
        if let pinyinNotice {
            let item = NSMenuItem(title: tr(pinyinNotice.title.zh, pinyinNotice.title.en),
                                  action: #selector(showPinyinNotice), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !AXIsProcessTrusted() {
            let item = NSMenuItem(title: tr("⚠️ 辅助功能未授权（点此设置）", "⚠️ Accessibility Not Allowed (Set Up…)"), action: #selector(openSettings), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        let settingsItem = NSMenuItem(title: tr("设置…", "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let benchItem = NSMenuItem(title: tr("测试平台…", "Test Bench…"), action: #selector(openTestBench), keyEquivalent: "")
        benchItem.target = self
        menu.addItem(benchItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: tr("退出 SwipeBoard", "Quit SwipeBoard"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

/// `SwipeBoard --snapshot out.png [word]`：离屏画一张键盘截图（含一次模拟滑动），不需要任何权限。
enum Snapshot {
    final class RecordingTextSink: TextSink {
        private(set) var text = ""
        func reset() { text = "" }
        func insert(_ s: String) { text += s }
        func deleteBackward(_ n: Int) { text.removeLast(min(n, text.count)) }
        func pressReturn() {}
        func moveCursor(by steps: Int) {}
        func deleteWords(_ count: Int) {}
        func extendSelectionByWords(_ delta: Int) {}
        func collapseSelection() {}
        func deleteSelection() {}
        func undo() {}
        func redo() {}
    }

    static func run(path: String, word: String, chinese: Bool) -> Int32 {
        guard let rep = keyboardImage(word: word, chinese: chinese) else { return 1 }
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { print(error); return 1 }
        print("已写入 \(path)")
        return 0
    }

    /// 离屏画一张键盘（含一次模拟滑动），宽 width pt、2 倍像素。环境变量 SNAP_* 见下面。
    static func keyboardImage(word: String, chinese: Bool, width w: CGFloat = 1200, background: Bool = true,
                              style: ((NSColor, NSColor, CGFloat, CGFloat)) -> Void = { _ in }) -> NSBitmapImageRep? {
        let langs = AppDelegate.loadLanguages()
        guard !langs.isEmpty else { return nil }
        let sink = RecordingTextSink()
        let controller = InputController(sink: sink, languages: langs)
        if chinese {
            guard langs.count > 1 else { print("没有中文（系统拼音未启用或缺词表）"); return nil }
            controller.tap(KeyboardLayout.keys(for: .letters).first { $0.action == .globe }!)
        }
        let view = KeyboardView(controller: controller)
        // SNAP_BIGSCREEN=1：大屏模式（字号“大”）；SNAP_HC=1 再加高对比。
        let env = ProcessInfo.processInfo.environment
        if env["SNAP_BIGSCREEN"] != nil {
            var o = BigScreenOptions()
            o.enabled = true
            o.highContrast = env["SNAP_HC"] != nil
            view.bigScreen = o
        }
        // SNAP_LAYERS=1：输出各层图层里实际显示的图拼起来的样子（见 layersSnapshot），高度和窗口一样取整。
        let layers = env["SNAP_LAYERS"] != nil
        let h = KeyboardView.height(forWidth: w)
        view.frame = CGRect(x: 0, y: 0, width: w, height: layers ? h.rounded() : h)
        var rng = SeededRandom(seed: 3)
        // 轨迹按时间显示：截图用假时钟，按真人速度滑，只画出最后一截彗星，每次一样。
        view.freezeTrailClockForSnapshot()
        if chinese, env["SNAP_ZH_DIRECT"] != nil, let engine = try? DirectChinese.load() {
            controller.setDirectChinese(engine)
            view.simulateSwipe(units: SwipeRecognizer.keyPath(for: word))
        } else if chinese, let context = env["SNAP_ZH_CONTEXT"], let model = try? ChinesePrediction.load() {
            controller.showSystemPredictions(context, using: model)
            print("联想", controller.predictions, "首屏", view.suggestionRow().items.count)
        } else {
            view.simulateSwipe(units: SwipeSynth.path(for: word, noise: 0.2, rng: &rng))
        }
        // 截图用的假系统候选（TextEdit 里 nihao 的实测结果）。
        if chinese, CommandLine.arguments.contains("--fake-system") {
            view.systemCandidates = ["你好", "👋", "你号", "你", "你哈", "尼", "泥", "腻", "妮", "拟"]
        }
        if chinese, env["SNAP_ZH_MORE"] != nil {
            let p = CGPoint(x: view.micRect.midX, y: view.micRect.midY)
            view.begin(at: p); view.end(at: p)
            print("展开", view.expanded, view.choiceLayout.count)
        }
        // SNAP_LIVE_TRAIL=1：轨迹按滑动中（没松手）的样子画（README 配图用）。假时钟停在最后一个点，和刚松手那一刻一样。
        if env["SNAP_LIVE_TRAIL"] != nil { view.showLiveTrailForSnapshot() }
        // SNAP_SPACE=1：滑完再点一下空格（看下一个词推荐）。
        if env["SNAP_SPACE"] != nil, let k = KeyboardLayout.keys(for: .letters).first(where: { $0.action == .space }) { controller.tap(k) }
        // SNAP_SHIFT=once|locked：滑完打开 Shift（locked 是大写锁定）；SNAP_SYMBOLS=1：滑完切到符号层。
        if let s = env["SNAP_SHIFT"], let k = KeyboardLayout.keys(for: .letters).first(where: { $0.action == .shift }) {
            let t = Date()
            controller.tap(k, now: t)
            if s == "locked" { controller.tap(k, now: t.addingTimeInterval(0.1)) }
        }
        if env["SNAP_SYMBOLS"] != nil, let k = KeyboardLayout.keys(for: controller.layer).first(where: { $0.action == .toggleLayer }) { controller.tap(k) }
        // SNAP_PRESS=字母：最后按住这个键不松开（大屏模式下会弹出放大字母）。
        if let k = env["SNAP_PRESS"] { view.pressForSnapshot(k) }
        // SNAP_DICTATING=1：画听写中的语音输入按钮。
        if ProcessInfo.processInfo.environment["SNAP_DICTATING"] != nil { view.dictationActive = true }
        // SNAP_HOVER=hide|grip|undo|mic：画指针停在这个按钮上的悬浮效果。
        if let h = ProcessInfo.processInfo.environment["SNAP_HOVER"] { view.setHoverForSnapshot(h) }
        // SNAP_LIFT=键名：大屏模式下让这个键浮起。SNAP_APPEARANCE=light|dark：指定浅色或深色外观（默认跟系统）。
        if let a = env["SNAP_APPEARANCE"] { view.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua) }
        if let k = env["SNAP_LIFT"] { view.liftForSnapshot(k) }
        print("模拟滑动 \(word) → 插入 \(sink.text.debugDescription)，候选 \(controller.candidates)"
              + "（\(controller.layer)、Shift \(controller.shift)、\(controller.currentLanguage)）")
        let g = view.glassStyle
        style((g.tint, g.border, g.borderWidth, g.radiusUnits))
        return layers ? view.layersSnapshot() : view.snapshot(background: background)
    }
}

/// 记下显示器每次刷新时主线程有没有跟上（探针用）。主线程卡住时刷新回调会被跳过，相邻两次的间隔变成几倍。
@available(macOS 14, *)
final class FrameRecorder: NSObject {
    private var link: CADisplayLink?
    private var stamps: [CFTimeInterval] = []

    private var observer: CFRunLoopObserver?
    /// 主线程一轮事件循环超过 8 ms 的：开始时间、时长、其中画图的时长、处理鼠标事件的时长。
    private var busy: [(CFTimeInterval, Double, Double, Double, Double)] = []

    func start(on view: NSView) {
        let l = view.displayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
        var t0: CFTimeInterval = 0, d0: CFTimeInterval = 0, h0: CFTimeInterval = 0, top0: CFTimeInterval = 0
        // 排在最后（order 最大），这样一轮的时长包含系统在休眠前做的重画和提交。
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, act in
            let now = CACurrentMediaTime()
            if act == .afterWaiting { t0 = now; d0 = KeyboardView.drawSeconds; h0 = KeyboardView.handlerSeconds; top0 = KeyboardView.topDrawSeconds; return }
            guard t0 > 0, now - t0 > 0.008 else { return }
            self?.busy.append((t0, (now - t0) * 1000, (KeyboardView.drawSeconds - d0) * 1000, (KeyboardView.handlerSeconds - h0) * 1000,
                               (KeyboardView.topDrawSeconds - top0) * 1000))
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        observer = obs
    }
    func stop() {
        link?.invalidate(); link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }
    @objc private func tick(_ l: CADisplayLink) { stamps.append(l.timestamp) }

    /// 统计：帧间隔中位数（即刷新率）、掉了几帧、最长的几次卡顿发生在哪个操作附近。
    func report(marks: [(CFTimeInterval, String)]) -> String {
        guard stamps.count > 10 else { return "刷新回调只有 \(stamps.count) 次\n" }
        let gaps = zip(stamps, stamps.dropFirst()).map { ($1 - $0, $1) }
        let nominal = gaps.map(\.0).sorted()[gaps.count / 2]
        var dropped = 0
        var worst: [(Double, String)] = []
        for (g, t) in gaps where g > nominal * 1.5 {
            dropped += Int((g / nominal).rounded()) - 1
            let near = marks.last { $0.0 <= t }?.1 ?? "开始前"
            worst.append((g * 1000, near))
        }
        worst.sort { $0.0 > $1.0 }
        var s = String(format: "刷新 %d 次，每帧 %.2f ms（%.0f Hz），掉帧 %d 帧（%.2f%%）\n",
                       gaps.count, nominal * 1000, 1 / nominal, dropped, Double(dropped) * 100 / Double(gaps.count + dropped))
        for (ms, near) in worst.prefix(8) { s += String(format: "  间隔 %.1f ms，前一个操作：%@\n", ms, near) }
        s += "主线程一轮超过 8 ms 的有 \(busy.count) 次（最长的几次：时长 / 其中画图（顶层）/ 处理鼠标事件）：\n"
        for (t, ms, draw, handler, top) in busy.sorted(by: { $0.1 > $1.1 }).prefix(12) {
            s += String(format: "  %.1f ms / 画图 %.1f（顶层 %.1f）/ 鼠标 %.1f，前一个操作：%@\n", ms, draw, top, handler, marks.last { $0.0 <= t }?.1 ?? "开始前")
        }
        return s
    }
}

/// 测速用的虚拟时钟：时间只在 idle 里往前走，到点的定时器按时间先后执行。提前画图走的是窗口里同一段调度代码
/// （KeyboardView.scheduleKeysPrewarm：停手 0.3 秒后开始，之后每 0.03 秒一张），只是时钟换成了这个。
/// 每画一张时钟多走 drawCost（真实窗口里一张约 10 ms）。
final class BenchClock: PrewarmClock {
    private(set) var t: CFTimeInterval = 1000
    private var timers: [(at: CFTimeInterval, seq: Int, f: () -> Void)] = []
    private var seq = 0
    private var drawn = 0
    /// 每次定时器实际花的时间（秒）：提前画图占的主线程。
    private(set) var busy: [Double] = []
    let drawCost = 0.01
    override func now() -> CFTimeInterval { t }
    override func after(_ delay: Double, _ f: @escaping () -> Void) { seq += 1; timers.append((t + delay, seq, f)) }
    override var windowless: Bool { true }
    override func didPrewarm() { drawn += 1; t += drawCost }

    /// 空闲 seconds 秒（期间到点的定时器都执行），返回调度里提前画了几张。
    @discardableResult
    func idle(_ seconds: Double) -> Int {
        let end = t + seconds, n0 = drawn
        while let i = timers.indices.min(by: { (timers[$0].at, timers[$0].seq) < (timers[$1].at, timers[$1].seq) }),
              timers[i].at <= end + 1e-9 {
            let e = timers.remove(at: i)
            t = max(t, e.at)
            let t0 = CACurrentMediaTime()
            autoreleasepool { e.f() }
            busy.append(CACurrentMediaTime() - t0)
        }
        t = max(t, end)
        return drawn - n0
    }

    /// 空闲到调度自己停下（没有排着的定时器）为止，最多 limit 秒。返回画了几张；到 limit 还没停返回 -1。
    @discardableResult
    func idleUntilQuiet(limit: Double = 120) -> Int {
        let n0 = drawn, end = t + limit
        while !timers.isEmpty, t < end { idle(0.05) }
        return timers.isEmpty ? drawn - n0 : -1
    }
}

/// `SwipeBoard --bench-draw 输出.json`：离屏测键盘每个操作在主线程上的耗时，并检查有没有漏画。
/// 宽 2380 pt、1 倍缩放，像素数相当于 MacBook Pro 上默认大小的键盘（约 1070 pt × 2 倍）或 4K 电视上 62% 宽的键盘。
///
/// 每个操作计的是窗口里那一帧主线程要做的事：处理事件，加上给要重画的层生成新图（KeyboardView.commitForBench）。
/// 不含系统提交画面。识别在后台，这里手动在计时之外完成。离屏连续跑时 CPU 是热的，比真实使用时快不少
/// （2026-11-29 实测真实窗口里同样的画图慢 5–10 倍），真实帧率用 --probe-frames 测。结果：
/// - draw_frame：滑动时每移动一步。
/// - draw_tap：点一个键，按下和松开各算一次。
/// - draw_toggle：切换大小写、符号层、语言后松开的那一次（按键底图已提前画好）。
/// - draw_release：滑动松手那一次，加上识别结果回来、候选栏出新候选那一次，取较大的。
/// - draw_big：大屏模式（浮起、实时首选，含高对比）下鼠标移动、滑动、气泡换字、点键、切换。
/// - draw_lang_big_max：大屏模式（含高对比）下切换语言：候选栏有候选、光标停在地球键上（浮起），按下和松开地球键，
///   取最长的一次。之前停手 1 秒（窗口里空闲时会提前画好要用的图），所以这一帧应该不用现画大图。
/// - release_en / release_zh：松手到出字（候选栏画好）的总耗时：松手那一帧、识别（在后台，但这里计入）、出字和候选栏重画。
///   中英文分别连续滑一组固定的词（合成轨迹）。
/// - draw_full：整块重画（第一次显示、缩放松手，没有缓存时）：顶层和按键底图各画一张。
/// - draw_prewarm_miss：切换语言、第一次使用这些帧里，没用提前画好的图、现画了大图的帧数（见 targetStep）。
///   提前画图由窗口里的调度代码在虚拟时钟（BenchClock）下完成。
/// - release_incomplete：松手到出字的各笔里，没识别完、没提交首选或候选栏没画出新候选的笔数。
/// - draw_stale_px：每个操作之后，把各层图层里的图拼起来，和按现在的状态整块现画的比较，最多有几个像素不同；
///   另外把键盘切到每种样子，比较缓存的按键底图和现画的。不是 0 说明有该更新的没更新。
enum DrawBench {
    static func run(path: String) -> Int32 {
        // 按行输出：BENCH_VERBOSE 的输出和 SWIPEBOARD_SLOWDRAW 写到标准错误的每层耗时按时间顺序交错。
        setvbuf(stdout, nil, _IOLBF, 0)
        let langs = AppDelegate.loadLanguages()
        // 要有两种语言，切换语言、另一种语言的底图缓存才检查得到（没启用系统拼音时会只有英文）。
        guard langs.count >= 2 else { print("测速需要中英两种语言（系统“拼音 - 简体”没启用？）"); return 1 }
        let sink = Snapshot.RecordingTextSink()
        let controller = InputController(sink: sink, languages: langs)
        var recognitions: [(work: () -> [SwipeCandidate], done: ([SwipeCandidate]) -> Void)] = []
        controller.runRecognition = { work, done in recognitions.append((work, done)) }
        let view = KeyboardView(controller: controller)
        // 这里测重画：实时首选不限频（每次送达都排下一次），换字的次数和以前一样。限频另测（--bench-live-preview）。
        view.livePreviewThrottle = .off
        controller.onChange = { [weak view] in view?.needsDisplay = true }
        // BENCH_SCALE=2 按 2 倍像素测（配 BENCH_DRAW_WIDTH=530 就是真实窗口里大屏模式键盘的像素），门禁用默认的 1 倍。
        PaintView.fallbackScale = CGFloat(Double(ProcessInfo.processInfo.environment["BENCH_SCALE"] ?? "") ?? 1)
        let w = CGFloat(Double(ProcessInfo.processInfo.environment["BENCH_DRAW_WIDTH"] ?? "") ?? 2380)
        // 高度取整：位图按整像素分配。
        // 提前画图用虚拟时钟驱动窗口里的调度代码（见 BenchClock）。
        let clock = BenchClock()
        view.prewarmClock = clock
        // 没用缓存、现画的图（见 targetStep）。
        var freshRenders: [String] = []
        view.onFreshRender = { freshRenders.append($0) }
        view.frame = CGRect(x: 0, y: 0, width: w, height: KeyboardView.height(forWidth: w).rounded())
        view.commitForBench()

        /// 做一个操作并生成要重画的图，返回毫秒。
        func step(_ f: () -> Void) -> Double {
            autoreleasepool {
                let t = CACurrentMediaTime()
                f()
                view.commitForBench()
                return (CACurrentMediaTime() - t) * 1000
            }
        }
        /// 要靠提前画好的图的一帧（切换语言、第一次使用）：计时，并检查这一帧没有现画大图。
        /// 按键底图、浮起的按键小图、放大字母、没有底的顶层都应该用缓存；普通（不浮起）的按键小图很便宜，
        /// 不提前画，允许现画。现画了不该现画的计入 prewarmMiss（门禁 draw_prewarm_miss 要求为 0）。
        var prewarmMiss = 0
        var targetFrames = 0
        func targetStep(_ name: String, _ f: () -> Void) -> Double {
            freshRenders = []
            let ms = step(f)
            targetFrames += 1
            let bad = freshRenders.filter { !$0.hasPrefix("按键小图") && $0 != "顶层（铺底）" }
            if !bad.isEmpty {
                prewarmMiss += 1
                if prewarmMiss <= 10 { print("没用提前画好的图：\(name) 现画了 \(bad)") }
            }
            return ms
        }
        /// 识别结果回来（在计时内：出字、候选栏重画）。
        func finishRecognition() -> Double {
            let jobs = recognitions.map { ($0.done, $0.work()) }   // 识别本身在后台，不计时
            recognitions = []
            return step { for (done, r) in jobs { done(r) } }
        }

        var stale = 0
        var staleAt = ""
        // 缓存的图一共占多少字节，每个检查点取最大（门禁 draw_cache_mb）。
        var cacheMax = 0
        var cacheMaxAt = ""
        func check(_ name: String) {
            let c = view.cacheBytesForBench.total
            if c > cacheMax {
                cacheMax = c
                let b = view.cacheBytesForBench
                func mb(_ n: Int) -> String { String(format: "%.1f", Double(n) / 1_048_576) }
                cacheMaxAt = "\(name)：按键底图 \(mb(b.keys))、小图 \(mb(b.tiles))、放大字母 \(mb(b.popups))、其他 \(mb(c - b.keys - b.tiles - b.popups)) MB"
            }
            let n = autoreleasepool { view.staleForBench() }
            if n > stale || n < 0 { stale = max(stale, n < 0 ? Int.max / 2 : n); staleAt = name }
        }

        var rng = SeededRandom(seed: 9)
        var frame: [Double] = []
        var release: [Double] = []
        // 每轮滑不同的词，候选栏每次都要重画。
        for (round, word) in ["weather", "people", "keyboard", "morning"].enumerated() {
            let units = SwipeSynth.path(for: word, noise: 0.2, rng: &rng)
            _ = step { view.beginForBench(units: units) }; check("滑动按下")
            for (k, p) in units.dropFirst().enumerated() {
                let ms = step { view.moveForBench(unit: p) }
                if round > 0 { frame.append(ms) }   // 第一轮预热
                if round == 0, k % 5 == 0 { check("滑动中") }
            }
            let up = step { view.endForBench(unit: units.last!) }
            check("滑动松手")
            let done = finishRecognition()
            check("识别结果出来")
            if round > 0 { release.append(max(up, done)) }
            _ = step { view.tapCandidateForBench(1) }
            check("点第 2 个候选")
        }

        var tap: [Double] = []
        for round in 0..<2 {
            for c in "qwertyuiopasdfghjkl" {
                guard let k = KeyboardLayout.keys(for: .letters).first(where: { $0.label == String(c) }) else { continue }
                let down = step { view.beginForBench(units: [k.center]) }
                if round == 0 { check("按下 \(c)") }
                let up = step { view.endForBench(unit: k.center) }
                if round == 0 { check("松开 \(c)") }
                if round > 0 { tap += [down, up] }
            }
        }

        // 退格左滑删词再滑回、空格滑动移动光标，只检查漏画。
        func center(_ a: KeyAction) -> CGPoint { KeyboardLayout.keys(for: controller.layer).first { $0.action == a }!.center }
        let bs = center(.backspace)
        _ = step { view.beginForBench(units: [bs]) }
        for k in 1...20 { _ = step { view.moveForBench(unit: CGPoint(x: bs.x - CGFloat(k) * 0.1, y: bs.y)) }; check("退格左滑") }
        for k in (0...19).reversed() { _ = step { view.moveForBench(unit: CGPoint(x: bs.x - CGFloat(k) * 0.1, y: bs.y)) }; check("退格滑回") }
        _ = step { view.endForBench(unit: bs) }; check("退格松手")
        let sp = center(.space)
        _ = step { view.beginForBench(units: [sp]) }
        for k in 1...10 { _ = step { view.moveForBench(unit: CGPoint(x: sp.x + CGFloat(k) * 0.1, y: sp.y)) }; check("空格滑动") }
        _ = step { view.endForBench(unit: CGPoint(x: sp.x + 1, y: sp.y)) }; check("空格松手")

        // 切换大小写、符号层、语言（窗口里底图在空闲时已提前画好：这里空闲到调度自己停下）。
        clock.idleUntilQuiet()
        var toggle: [Double] = []
        for round in 0..<3 {
            for (a, name) in [(KeyAction.shift, "Shift"), (.shift, "Shift"), (.toggleLayer, "符号层"), (.toggleLayer, "字母层"),
                              (.globe, "切换语言"), (.globe, "切换语言")] {
                let k = center(a)
                _ = step { view.beginForBench(units: [k]) }
                let ms = step { view.endForBench(unit: k) }
                if round > 0 { toggle.append(ms) }
                if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil { print(String(format: "  %@ %.2f ms", name, ms)) }
                if round == 0 { check(name) }
                clock.idleUntilQuiet()
            }
        }

        // 按键底图的缓存：把键盘依次切到每种样子，比较缓存的图和现画的。
        clock.idleUntilQuiet()
        var checkedLooks = 0
        func checkCache(_ name: String) {
            guard let n = view.staleKeysCachePixels() else { return }
            checkedLooks += 1
            if n > stale { stale = n; staleAt = "按键底图缓存：\(name)（\(controller.layer)、Shift \(controller.shift)、\(controller.currentLanguage)）" }
        }
        func press(_ a: KeyAction, _ now: Date = Date()) {
            controller.tap(KeyboardLayout.keys(for: controller.layer).first { $0.action == a }!, now: now)
        }
        let t0 = Date()
        if controller.shift != .off { press(.shift, t0.addingTimeInterval(-5)) }
        if controller.shift != .off { press(.shift, t0.addingTimeInterval(-4)) }
        checkCache("小写")
        press(.shift, t0); checkCache("Shift")
        press(.shift, t0.addingTimeInterval(0.1)); checkCache("大写锁定")
        press(.shift, t0.addingTimeInterval(1)); checkCache("回到小写")
        press(.toggleLayer); checkCache("符号层")
        let lang0 = controller.currentLanguage
        press(.toggleLayer); press(.globe); checkCache("另一种语言")
        if controller.currentLanguage == lang0 { stale = max(stale, 1); staleAt = "按了地球键语言没换，另一种语言检查不到" }
        press(.globe); checkCache("切回语言")
        print("按键底图缓存检查了 \(checkedLooks) 种样子")
        if checkedLooks < 5 { stale = max(stale, 1); staleAt = "按键底图缓存检查不到 5 种样子" }

        // 大屏模式：浮起、实时首选；再加高对比。
        var previews: [(work: () -> (text: String, hint: String?)?, done: ((text: String, hint: String?)?) -> Void)] = []
        view.runPreview = { work, done in previews.append((work, done)) }
        /// 实时首选算完（识别本身在后台，不计时；气泡出现、换字计时）。
        func finishPreviews() -> Double {
            var total = 0.0
            while !previews.isEmpty {
                let p = previews.removeFirst()
                let r = p.work()
                total += step { p.done(r) }
            }
            return total
        }
        var big: [Double] = []
        var langBig: [Double] = []
        var bubbleTexts: Set<String> = []
        var popupShown = 0
        for contrast in [false, true] {
            var o = BigScreenOptions()
            o.enabled = true
            o.highContrast = contrast
            // 换主题、字号时，上一轮留下的浮起键还在：立刻检查它有没有跟着换。
            view.bigScreen = o
            view.commitForBench()
            check(contrast ? "换成高对比（浮起的键还在）" : "打开大屏模式")
            clock.idleUntilQuiet()
            let tag = contrast ? "高对比" : "大屏"
            // 鼠标划过第二排。
            for c in "asdfghjkl" {
                guard let k = KeyboardLayout.keys(for: .letters).first(where: { $0.label == String(c) }) else { continue }
                big.append(step { view.hoverForBench(unit: k.center) })
                check("\(tag)：鼠标移到 \(c)")
            }
            // 悬停在空格上（浮起），再按住横滑移动光标：小图层从浮起的范围变回普通键的范围。退格左滑同样。
            for (a, dir, name) in [(KeyAction.space, CGFloat(1), "空格"), (.backspace, -1, "退格")] {
                let k = center(a)
                _ = step { view.hoverForBench(unit: k) }; check("\(tag)：悬停\(name)")
                _ = step { view.beginForBench(units: [k]) }; check("\(tag)：按下\(name)")
                for i in 1...8 { big.append(step { view.moveForBench(unit: CGPoint(x: k.x + dir * CGFloat(i) * 0.15, y: k.y)) }); check("\(tag)：\(name)横滑") }
                _ = step { view.endForBench(unit: CGPoint(x: k.x + dir * 1.2, y: k.y)) }; check("\(tag)：\(name)松手")
            }
            // 带实时首选的滑动。
            let units = SwipeSynth.path(for: "weather", noise: 0.2, rng: &rng)
            _ = step { view.beginForBench(units: units) }
            for (k, p) in units.dropFirst().enumerated() {
                big.append(step { view.moveForBench(unit: p) })
                if k % 4 == 0 {
                    big.append(finishPreviews())
                    check("\(tag)：滑动中（实时首选）")
                    bubbleTexts.insert(view.bubbleTextForBench ?? "-")
                }
            }
            _ = step { view.endForBench(unit: units.last!) }
            _ = finishPreviews()
            check("\(tag)：滑动松手")
            _ = finishRecognition()
            check("\(tag)：识别结果出来")
            // 点键、切换。
            for c in "qwe" {
                guard let k = KeyboardLayout.keys(for: .letters).first(where: { $0.label == String(c) }) else { continue }
                big.append(step { view.beginForBench(units: [k.center]) }); check("\(tag)：按下 \(c)")
                if view.popupShownForBench { popupShown += 1 }
                big.append(step { view.endForBench(unit: k.center) }); check("\(tag)：松开 \(c)")
            }
            for a in [KeyAction.shift, .toggleLayer, .toggleLayer] {
                let k = center(a)
                _ = step { view.beginForBench(units: [k]) }
                big.append(step { view.endForBench(unit: k) })
                check("\(tag)：切换")
            }
            // 切换语言：先滑一个词（候选栏有候选，切换后要清空），空闲一会儿（窗口里空闲时提前画图），
            // 光标停在地球键上（浮起），按下、松开；再空闲一会儿，切回来。
            let wordPath = SwipeSynth.path(for: "people", noise: 0.2, rng: &rng)
            _ = step { view.beginForBench(units: wordPath) }
            for p in wordPath.dropFirst() { _ = step { view.moveForBench(unit: p) } }
            _ = step { view.endForBench(unit: wordPath.last!) }
            _ = finishPreviews()
            _ = finishRecognition()
            check("\(tag)：切换语言前的滑动")
            let g = center(.globe)
            for _ in 0..<2 {
                // 停手 1 秒（窗口里的调度这段时间能提前画 18 张，切换语言要用的排在最前）。
                clock.idle(1)
                _ = step { view.hoverForBench(unit: g) }
                let down = targetStep("\(tag)：按下地球键") { view.beginForBench(units: [g]) }
                check("\(tag)：按下地球键")
                let up = targetStep("\(tag)：松开地球键") { view.endForBench(unit: g) }
                check("\(tag)：切换语言")
                big += [down, up]
                langBig += [down, up]
                if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil { print(String(format: "  %@ 地球键 按下 %.2f / 松开 %.2f ms", tag, down, up)) }
            }
        }
        // 浮起的键和气泡都在时换字号。
        if let k = KeyboardLayout.keys(for: .letters).first(where: { $0.label == "g" }) {
            _ = step { view.hoverForBench(unit: k.center) }
            var o = view.bigScreen
            o.fontScale = 1.3
            view.bigScreen = o
            view.commitForBench()
            check("换字号（浮起的键还在）")
        }
        view.bigScreen = BigScreenOptions()
        view.commitForBench()
        check("关掉大屏模式")
        print("放大字母弹出过 \(popupShown) 次")
        if popupShown < 6 { stale = max(stale, 1); staleAt = "放大字母没有弹出（应在 6 次按下时弹出），检查不到" }
        print("实时首选出现过：\(bubbleTexts.sorted())")
        // 气泡至少要换过一次字，“换字后重画”才算检查到。
        if bubbleTexts.subtracting(["-"]).count < 2 { stale = max(stale, 1); staleAt = "实时首选没有换过字，检查不到换字后的重画" }

        // 语音输入键：听写中变红，结束恢复。
        view.dictationActive = true
        view.commitForBench()
        check("听写中")
        view.dictationActive = false
        view.commitForBench()
        check("听写结束")

        // 超宽屏上选大预设：键盘高度不能超过可用高度，宽高比不能变（不然底行会被裁掉）。
        for (vf, width) in [(CGRect(x: 0, y: 0, width: 3440, height: 1400), 0.8), (CGRect(x: 0, y: 25, width: 1512, height: 920), 0.8),
                            (CGRect(x: 0, y: 0, width: 1920, height: 1050), 0.25)] {
            var p = KeyboardPanel.Placement.standard
            p.width = width
            let f = KeyboardPanel.frame(for: p, in: vf)
            let ok = f.height <= vf.height + 0.5 && abs(f.height - KeyboardView.height(forWidth: f.width).rounded()) <= 1
                && vf.contains(f.insetBy(dx: 0.5, dy: 0.5))
            if !ok { stale = max(stale, 1); staleAt = "可用区域 \(vf.size) 选 \(Int(width * 100))%：键盘 \(f) 超出或比例不对" }
        }

        // 松手到出字（候选栏画好）：松手那一帧 + 识别（窗口里在后台队列，这里在本线程跑，计入）+ 出字、候选栏重画。
        // 中英文各滑一组词，每笔之间不留空闲（和连续滑动一样）。
        var releaseLatency: [String: [Double]] = [:]
        // 每一笔都要识别完、提交首选并画出新候选，做不到的计入 release_incomplete（门禁要求为 0）。
        var releaseIncomplete = 0
        var releaseSamples = 0
        for (lang, words) in [("en", ["the", "people", "would", "about", "think", "really", "something", "because", "world", "little",
                                      "thanks", "before", "should", "great", "never", "always"]),
                              ("zh", ["nihao", "women", "zhongguo", "xiexie", "shenme", "keyi", "zhidao", "xianzai"])] {
            while controller.language.kind != (lang == "en" ? .english : .pinyin) { press(.globe) }
            var rng2 = SeededRandom(seed: 17)
            for (n, w) in words.enumerated() {
                let units = SwipeSynth.path(for: w, noise: 0.2, rng: &rng2)
                _ = step { view.beginForBench(units: units) }
                for p in units.dropFirst() { _ = step { view.moveForBench(unit: p) } }
                let before = controller.candidates
                sink.reset()
                let t = CACurrentMediaTime()
                view.endForBench(unit: units.last!)
                view.commitForBench()
                // 识别可能在回调里再排一次（焦点变了时用通用词表重跑），排空为止。
                var ran = 0, empty = 0
                while !recognitions.isEmpty, ran < 8 {
                    let jobs = recognitions
                    recognitions = []
                    for j in jobs { let r = j.work(); ran += 1; if r.isEmpty { empty += 1 }; j.done(r) }
                }
                view.commitForBench()
                let ms = (CACurrentMediaTime() - t) * 1000
                releaseSamples += 1
                let submitted = controller.candidates.first.map {
                    sink.text == $0 || (lang == "en" && sink.text == " " + $0)
                } ?? false
                let painted = autoreleasepool { view.candidatesPaintedForBench() }
                if ran == 0 || empty > 0 || !recognitions.isEmpty || controller.isRecognizing
                    || controller.candidates == before || !submitted || !painted {
                    releaseIncomplete += 1
                    print("松手到出字（\(lang) \(w)）没有完成：识别 \(ran) 次，空结果 \(empty) 次，提交 \(sink.text.debugDescription)，候选 \(controller.candidates)，已画 \(painted)")
                }
                if n > 0 { releaseLatency[lang, default: []].append(ms) }   // 第一笔预热
            }
            check("松手到出字（\(lang)）")
        }
        if controller.language.kind != .english { press(.globe) }

        var full: [Double] = []
        for _ in 0..<5 { full.append(autoreleasepool { view.fullRenderForBench() }) }

        // 第一次使用（放在整块重画之后，不改变前面各项的测量条件）：收起再显示键盘（缓存全清），空闲一会儿（窗口里的提前画图调度在虚拟时钟下跑，
        // 见 BenchClock），然后第一次做某个操作，取最长的一帧。
        // - draw_first_toggle_max：空闲 1 秒后，符号层来回、Shift 两次、切换语言来回（光标先移到键上，大屏模式会浮起），
        //   每两次之间空闲 0.3 秒，切换语言后 0.8 秒（--probe-frames 的节奏）。普通、大屏、高对比三种。
        // - draw_first_hover_max：大屏模式（含高对比）空闲 4 秒后，鼠标划过字母层除数字行以外的每个键，再点每个字母
        //   （弹出放大字母）。数字行的小图排在最后，缓存放不下时现画，不计。
        var firstToggle: [Double] = []
        var firstHover: [Double] = []
        var topBaseMismatch = 0
        // 收起再显示后空闲 4 秒，提前画图一共占主线程多久、最长一张多久、几张（大屏、高对比）。
        var prewarmTotal: [Double] = [], prewarmLongest = 0.0, prewarmCount = 0
        let verbose = ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil
        func tapKey(_ k: CGPoint, _ name: String, _ out: inout [Double]) {
            out.append(targetStep("\(name)：移到键上") { view.hoverForBench(unit: k) })
            out.append(targetStep("\(name)：按下") { view.beginForBench(units: [k]) })
            out.append(targetStep("\(name)：松开") { view.endForBench(unit: k) })
        }
        for mode in ["普通", "大屏", "高对比"] {
            var o = BigScreenOptions()
            o.enabled = mode != "普通"
            o.highContrast = mode == "高对比"
            view.bigScreen = o
            if controller.shift != .off { press(.shift, Date().addingTimeInterval(-5)) }
            if controller.shift != .off { press(.shift, Date().addingTimeInterval(-4)) }
            view.reshowForBench()
            view.commitForBench()
            var drawn = clock.idle(1)
            for (a, idle) in [(KeyAction.toggleLayer, 0.3), (.toggleLayer, 0.3), (.shift, 0.3), (.shift, 0.3), (.globe, 0.8), (.globe, 0.8)] {
                // 两次 Shift 隔开 0.4 秒以上（不然是双击、大写锁定）。忙等而不是 sleep：sleep 时 CPU 降频，
                // 下一步会比测速里其他步骤慢好几倍（实测 0.7 → 4.5 ms），数字没法比。
                if a == .shift, controller.shift == .once { let t = CACurrentMediaTime(); while CACurrentMediaTime() - t < 0.45 {} }
                let n = firstToggle.count
                tapKey(center(a), "第一次使用（\(mode)）\(a)", &firstToggle)
                check("第一次使用（\(mode)）：\(a)")
                if verbose { print(String(format: "  第一次 %@ %@：移到键上 %.2f / 按下 %.2f / 松开 %.2f ms", mode, "\(a)", firstToggle[n], firstToggle[n + 1], firstToggle[n + 2])) }
                drawn += clock.idle(idle)
            }
            if controller.shift != .off { press(.shift, Date().addingTimeInterval(-5)) }
            if controller.shift != .off { press(.shift, Date().addingTimeInterval(-4)) }
            let m = view.topBaseMismatchForBench()
            if m != 0 { print("顶层铺底和整个现画不一样（\(mode)）：\(m) 像素"); topBaseMismatch = max(topBaseMismatch, m < 0 ? 1 : m) }
            if verbose { print("  \(mode)：切换期间提前画了 \(drawn) 张") }
            guard mode != "普通" else { continue }
            view.reshowForBench()
            view.commitForBench()
            let busy0 = clock.busy.count
            let pre = clock.idle(4)
            let busy = clock.busy[busy0...]
            prewarmTotal.append(busy.reduce(0, +) * 1000)
            prewarmLongest = max(prewarmLongest, (busy.max() ?? 0) * 1000)
            prewarmCount = max(prewarmCount, pre)
            let letters = KeyboardLayout.keys(for: .letters).filter { !$0.label.allSatisfy(\.isNumber) }
            for k in letters { firstHover.append(targetStep("第一次使用（\(mode)）：划过 \(k.label)") { view.hoverForBench(unit: k.center) }) }
            check("第一次使用（\(mode)）：鼠标划过每个键")
            for k in letters where k.isLetter {
                firstHover.append(targetStep("第一次使用（\(mode)）：按下 \(k.label)") { view.beginForBench(units: [k.center]) })
                firstHover.append(targetStep("第一次使用（\(mode)）：松开 \(k.label)") { view.endForBench(unit: k.center) })
            }
            check("第一次使用（\(mode)）：点每个字符键")
            let c = view.cacheBytesForBench
            func mb(_ b: Int) -> String { String(format: "%.1f MB", Double(b) / 1_048_576) }
            print("\(mode)：空闲 4 秒提前画了 \(pre) 张；缓存：按键底图 \(mb(c.keys))，按键小图 \(c.tileCount) 张 \(mb(c.tiles))，"
                  + "放大字母 \(c.popupCount) 张 \(mb(c.popups))，顶层的底 \(mb(c.topBase))；整块键盘一张 \(mb(c.keyboard))")
        }
        if verbose, let i = firstHover.indices.max(by: { firstHover[$0] < firstHover[$1] }) { print(String(format: "  第一次划过 / 点键最长 %.2f ms（第 %d 步）", firstHover[i], i)) }
        view.bigScreen = BigScreenOptions()
        view.commitForBench()
        if topBaseMismatch > 0 { stale = max(stale, topBaseMismatch); staleAt = "顶层铺底和整个现画不一样" }

        // 按键底图层去掉了顶栏区域（keysFrame）、挖掉了地球键那块（由 globeLabelView 按语言补上）：拼起来和整块键盘大小的图逐字节一样，
        // 两种语言的整张底图只在地球键那块不同。深色、浅色外观，普通、大屏（字号大）、高对比。
        // 浮起的键、放大字母拆成的两层叠起来和整张画的逐字节一样（三种字号）。
        var marginInk = 0, liftDiff = 0, liftChecked = 0, liftLayered = 0
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            view.appearance = NSAppearance(named: appearance)
            for mode in ["普通", "大屏", "高对比"] {
                var o = BigScreenOptions()
                o.enabled = mode != "普通"
                o.highContrast = mode == "高对比"
                view.bigScreen = o
                if verbose { print("  \(appearance.rawValue)、\(mode)：") }
                let n = autoreleasepool { view.keysTrimMismatchForBench(verbose: verbose) }
                if n > 0 { print("按键底图裁掉顶栏、挖掉地球键后和整张图不一样（\(appearance.rawValue)、\(mode)）：\(n) 像素") }
                marginInk += n
                guard mode != "普通" else { continue }
                for font in [1, 1.15, 1.3] {
                    o.fontScale = font
                    view.bigScreen = o
                    let d = view.liftLayersMismatchForBench(checked: &liftChecked, layered: &liftLayered)
                    if d > 0 { print("浮起的键、放大字母分两层和整张画的不一样（\(appearance.rawValue)、\(mode)、字号 \(font)）：\(d) 像素") }
                    liftDiff += d
                }
            }
        }
        view.appearance = nil
        view.bigScreen = BigScreenOptions()
        view.commitForBench()
        print("浮起的键、放大字母比较了 \(liftChecked) 张，其中分层的 \(liftLayered) 张")
        // 大多数都该分层：不分层的话图没变小，也检查不到。
        if liftLayered * 2 < liftChecked { liftDiff += 1 }
        if liftDiff > 0 { stale = max(stale, liftDiff); staleAt = "浮起的键、放大字母分两层和整张画的不一样" }
        if marginInk > 0 { stale = max(stale, marginInk); staleAt = "按键底图裁掉顶栏、挖掉地球键后和整张图不一样" }

        // 预画调度和图片缓存的回归检查（缩放时停、收起时按着键、换像素倍数、打开放大字母），见 DrawRegressions。
        let reg = DrawRegressions.run(view: view, clock: clock, controller: controller, takePreviews: {
            let ps = previews
            previews = []
            return ps.map { p in { p.done(p.work()) } }
        }) {
            var ran = 0
            while !recognitions.isEmpty, ran < 8 {
                let jobs = recognitions
                recognitions = []
                for j in jobs { j.done(j.work()); ran += 1 }
            }
            return ran
        }
        for m in reg.prewarm { print("预画回归检查没通过：\(m)") }
        for m in reg.stale { print("绘制回归检查没通过：\(m)") }
        prewarmMiss += reg.prewarm.count
        if !reg.stale.isEmpty { stale = max(stale, reg.stale.count); staleAt = "绘制回归检查：\(reg.stale[0])" }

        print(String(format: "缓存的图最多 %.1f MB（%@）", Double(cacheMax) / 1_048_576, cacheMaxAt))
        print(String(format: "显示后空闲 4 秒提前画 %d 张，共占主线程 %.1f ms，最长一张 %.2f ms", prewarmCount, prewarmTotal.max() ?? -1, prewarmLongest))
        print("要靠提前画好的图的 \(targetFrames) 帧里，\(prewarmMiss) 帧现画了大图；松手到出字 \(releaseSamples) 笔里 \(releaseIncomplete) 笔没完成")

        func q(_ a: [Double], _ p: Double) -> Double { let s = a.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }
        let out: [String: Double] = [
            "draw_frame_p50_ms": q(frame, 0.5), "draw_frame_p95_ms": q(frame, 0.95),
            "draw_tap_p95_ms": q(tap, 0.95), "draw_toggle_p95_ms": q(toggle, 0.95), "draw_release_p95_ms": q(release, 0.95),
            "draw_full_ms": q(full, 0.5), "draw_cache_mb": cacheMax > 0 ? Double(cacheMax) / 1_048_576 : -1, "draw_stale_px": Double(stale), "draw_big_p95_ms": q(big, 0.95),
            "draw_lang_big_max_ms": langBig.max() ?? -1,
            "draw_first_toggle_max_ms": firstToggle.max() ?? -1, "draw_first_hover_max_ms": firstHover.max() ?? -1,
            "draw_prewarm_total_ms": prewarmTotal.max() ?? -1, "draw_prewarm_longest_ms": prewarmLongest, "draw_prewarm_count": Double(prewarmCount),
            "release_en_p50_ms": q(releaseLatency["en"] ?? [-1], 0.5), "release_en_p95_ms": q(releaseLatency["en"] ?? [-1], 0.95),
            "release_zh_p50_ms": q(releaseLatency["zh"] ?? [-1], 0.5), "release_zh_p95_ms": q(releaseLatency["zh"] ?? [-1], 0.95),
            // 一帧都没检查到（或一笔都没测）算测量失败。
            "draw_prewarm_miss": targetFrames > 0 ? Double(prewarmMiss) : -1,
            "release_incomplete": releaseSamples > 0 ? Double(releaseIncomplete) : -1,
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
// `SwipeBoard --bench-live-preview 输出.json`：实时首选限频前后的识别次数、CPU、气泡延迟（见 LivePreviewBench）。
if let i = args.firstIndex(of: "--bench-live-preview"), i + 1 < args.count {
    _ = NSApplication.shared
    exit(LivePreviewBench.run(path: args[i + 1]))
}
// `SwipeBoard --check-logic`：App 这一层的无界面逻辑检查（见 AppLogicChecks）。
if args.contains("--check-logic") {
    exit(AppLogicChecks.run())
}
// `SwipeBoard --render-banner out.png [--zh]`：画 README 顶部和 GitHub 社交预览用的横幅（1280×640，2 倍像素）。
if let i = args.firstIndex(of: "--render-banner"), i + 1 < args.count {
    _ = NSApplication.shared
    exit(Banner.render(path: args[i + 1], chinese: args.contains("--zh")))
}
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    _ = NSApplication.shared
    exit(Snapshot.run(path: args[i + 1], word: i + 2 < args.count ? args[i + 2] : "hello",
                      chinese: args.contains("--zh")))
}

// 在 AppDelegate 启动前打开计数：启动时第一次读焦点也要数进去。
AXCount.enabled = args.contains("--probe-ax-count")
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
