import AppKit
import SwiftUI

/// 设置窗口要读写的 App 状态（AppDelegate 实现）。菜单和设置窗口改的是同一份状态。
protocol SettingsHost: AnyObject {
    var bigScreen: BigScreenOptions { get set }
    var autoHideInFullscreen: Bool { get set }
    var followFocus: Bool { get set }
    /// 当前模式（普通 / 大屏）下键盘宽度占屏幕宽度的比例。
    var keyboardWidth: Double { get set }
    func resetPlacement()
    var gestureAvailable: Bool { get }
    var dictationEngine: Dictation.Engine { get set }
    var dailyEnabled: Bool { get set }
    var directChineseEnabled: Bool { get set }
    var wordLearning: Bool { get set }
    var learnedWordCount: Int { get }
    func clearLearnedWords()
    func openDailyFolder()
    func deleteDaily()
    func openTestBench()
}

/// 设置窗口的数据：每个属性直接读写 App 的状态，改完通知界面刷新。
final class SettingsModel: ObservableObject {
    weak var host: SettingsHost?
    /// 辅助功能权限（窗口开着时每秒查一次，授权后马上变）。
    @Published private(set) var trusted = SettingsModel.isTrusted()
    /// 调试：SWIPEBOARD_FAKE_UNTRUSTED=1 时按“未授权”显示（检查引导的样子）。
    static func isTrusted() -> Bool {
        ProcessInfo.processInfo.environment["SWIPEBOARD_FAKE_UNTRUSTED"] == nil && AXIsProcessTrusted()
    }
    @Published private(set) var dailyCount = DailyRecorder.count()
    private var timer: Timer?
    private var lastGestureAvailable: Bool?

    init(host: SettingsHost) { self.host = host }

    private func set(_ f: (SettingsHost) -> Void) {
        guard let host else { return }
        objectWillChange.send()
        f(host)
    }

    var bigScreen: BigScreenOptions {
        get { host?.bigScreen ?? BigScreenOptions() }
        set { set { $0.bigScreen = newValue } }
    }
    var autoHide: Bool {
        get { host?.autoHideInFullscreen ?? true }
        set { set { $0.autoHideInFullscreen = newValue } }
    }
    var followFocus: Bool {
        get { host?.followFocus ?? false }
        set { set { $0.followFocus = newValue } }
    }
    /// 大小预设里离当前宽度最近的一档（拖动缩放后可能不在预设上）。
    var width: Double {
        get {
            let w = host?.keyboardWidth ?? 0.35
            return KeyboardPanel.Placement.presets.min { abs($0 - w) < abs($1 - w) } ?? w
        }
        set { set { $0.keyboardWidth = newValue } }
    }
    var widthIsPreset: Bool {
        let w = host?.keyboardWidth ?? 0
        return KeyboardPanel.Placement.presets.contains { abs($0 - w) < 0.01 }
    }
    /// 远看提示开了几项。
    var aidsOn: Int { [bigScreen.focus, bigScreen.liveTop, bigScreen.popup, bigScreen.spaceHint].filter { $0 }.count }
    var dictationEngine: Dictation.Engine {
        get { host?.dictationEngine ?? .system }
        set { set { $0.dictationEngine = newValue } }
    }
    var directChinese: Bool {
        get { host?.directChineseEnabled ?? false }
        set { set { $0.directChineseEnabled = newValue } }
    }
    var wordLearning: Bool {
        get { host?.wordLearning ?? true }
        set { set { $0.wordLearning = newValue } }
    }
    var learnedCount: Int { host?.learnedWordCount ?? 0 }
    var daily: Bool {
        get { host?.dailyEnabled ?? false }
        set { set { $0.dailyEnabled = newValue } }
    }

    /// App 那边（菜单）改了状态时调用，让窗口刷新。
    func refresh() {
        objectWillChange.send()
        trusted = Self.isTrusted()
        dailyCount = DailyRecorder.count()
    }

    func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let t = Self.isTrusted()
            if t != self.trusted { self.trusted = t }
            // 触控板接上、断开后，“四指轻点可用”跟着变。
            let g = self.host?.gestureAvailable
            if g != self.lastGestureAvailable { self.lastGestureAvailable = g; self.objectWillChange.send() }
        }
    }
    func stopPolling() { timer?.invalidate(); timer = nil }

    func requestAccessibility() {
        // 系统的授权提示（会把本程序加进列表），再打开系统设置的对应页面。
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    /// “远看提示”展开着。
    @State private var aidsExpanded = false

    var body: some View {
        Form {
            if !model.trusted { permissionSection }
            Section(tr("通用", "General")) {
                Picker(tr("键盘大小", "Keyboard size"), selection: $model.width) {
                    ForEach(KeyboardPanel.Placement.presets, id: \.self) { p in
                        Text(tr("屏幕宽度 \(Int((p * 100).rounded()))%", "\(Int((p * 100).rounded()))% of screen width")).tag(p)
                    }
                }
                if !model.widthIsPreset {
                    Text(tr("现在的大小是拖动缩放调的，不在预设上（显示的是最接近的一档）。",
                            "The current size was set by dragging and isn't a preset (the closest preset is shown).")).font(.caption).foregroundStyle(.secondary)
                }
                Button(tr("恢复默认大小和位置", "Reset size and position")) { model.host?.resetPlacement(); model.refresh() }
                Toggle(tr("前台 App 全屏时自动隐藏", "Hide while the front app is full screen"), isOn: $model.autoHide)
                Toggle(isOn: $model.followFocus) {
                    Text(tr("跟着输入框", "Follow the text field"))
                    Text(tr("点进文本框时自动弹出键盘，放在它旁边（不盖住它），离开输入框后自动隐藏。收成贴边小图标时照样弹出，离开后回到小图标；用快捷键、四指轻点或隐藏按钮手动隐藏后不再自动弹出，直到你再叫出一次。关掉时键盘固定在设好的位置。Chrome 和 Electron 应用（如 VS Code）会因此打开辅助功能支持，VS Code 可能提示“检测到屏幕阅读器”。",
                            "Show the keyboard when you click into a text field, place it next to the field without covering it, and hide it when you leave the field. It also pops out of the edge icon and goes back there afterwards. After you hide it yourself (shortcut, four-finger tap or the hide button), it stays hidden until you bring it back. When off, the keyboard stays where you put it. Chrome and Electron apps (such as VS Code) turn on their accessibility support for this; VS Code may say it detected a screen reader."))
                }
                Picker(tr("语音输入（候选栏的 🎤）", "Voice input (🎤 in the candidate bar)"), selection: $model.dictationEngine) {
                    ForEach(Dictation.Engine.allCases, id: \.self) { e in
                        Text(e.title + ((e == .handy && !Dictation.handyInstalled) || (e == .wispr && !Dictation.wisprInstalled)
                                        ? tr("（未安装）", " (not installed)") : "")).tag(e)
                    }
                }
                if model.dictationEngine == .handy {
                    if !Dictation.handyInstalled {
                        HStack(spacing: 4) {
                            Text(tr("还没有安装 Handy（免费、开源、离线语音输入），可以在这里下载：", "Handy (free, open source, offline) isn't installed. Get it at"))
                            Link("handy.computer", destination: URL(string: "https://handy.computer")!)
                        }
                        .font(.callout).foregroundStyle(.secondary)
                    } else if !Dictation.handyRunning {
                        Text(tr("Handy 没在运行，用之前先打开它。", "Handy isn't running — open it before using voice input."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if model.dictationEngine == .wispr {
                    Group {
                        if !Dictation.wisprInstalled {
                            Text(tr("还没有安装 Wispr Flow。", "Wispr Flow isn't installed."))
                        } else if !Dictation.wisprHandsFreeSet {
                            Text(tr("在 Wispr Flow 的设置里给“免手持”设一个快捷键，键盘按这个快捷键开始、结束听写。",
                                    "Set a hands-free shortcut in Wispr Flow's settings; the keyboard presses it to start and stop dictation."))
                        } else if !Dictation.wisprRunning {
                            Text(tr("Wispr Flow 没在运行，用之前先打开它。", "Wispr Flow isn't running — open it before using voice input."))
                        }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("显示 / 隐藏：⌃⌥Space、菜单栏图标", "Show / hide: ⌃⌥Space, the menu bar icon")
                         + ((model.host?.gestureAvailable ?? false)
                            ? tr("、四指轻点触控板", ", or a four-finger tap on the trackpad")
                            : tr("（四指轻点不可用：读不到触控板）", " (four-finger tap unavailable: trackpad not readable)")))
                    Text(tr("把键盘拖出屏幕左右边缘，或快速往左右一甩，收起成贴边小图标；点图标展开。",
                            "Drag the keyboard past the left or right screen edge, or flick it sideways, to tuck it into a small edge icon; click the icon to bring it back."))
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle(tr("大屏模式", "Big-screen mode"), isOn: $model.bigScreen.enabled)
                // 关着时只显示开关；打开后三行：风格、字号、可展开的远看提示。
                if model.bigScreen.enabled {
                    Picker(tr("风格", "Style"), selection: $model.bigScreen.highContrast) {
                        Text(tr("跟随系统", "Match system")).tag(false)
                        Text(tr("高对比", "High contrast")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    Picker(tr("字号", "Text size"), selection: $model.bigScreen.fontScale) {
                        ForEach(BigScreenOptions.fontScales, id: \.1) { name, scale in Text(name).tag(scale) }
                    }
                    .pickerStyle(.segmented)
                    DisclosureGroup(isExpanded: $aidsExpanded) {
                        Toggle(tr("光标所在的键浮起", "Lift the key under the pointer"), isOn: $model.bigScreen.focus)
                        Toggle(tr("滑动时显示实时首选", "Show the top suggestion while swiping"), isOn: $model.bigScreen.liveTop)
                        Toggle(tr("点键时弹出放大的字母", "Pop up an enlarged letter on tap"), isOn: $model.bigScreen.popup)
                        Toggle(tr("在空格键上显示拼音首选词", "Show the first Pinyin candidate on the space bar"), isOn: $model.bigScreen.spaceHint)
                    } label: {
                        // 整行都能点开 / 收起（系统的 DisclosureGroup 只有左边的小箭头能点，太难点中）。
                        HStack {
                            Text(tr("远看提示", "Viewing aids"))
                            Spacer()
                            Text(tr("已开 \(model.aidsOn)/4 项", "\(model.aidsOn) of 4 on")).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation { aidsExpanded.toggle() } }
                    }
                }
            } header: {
                Text(tr("大屏模式（电视）", "Big-screen mode (TV)"))
            } footer: {
                FooterText(tr("为电视设计：远处更容易对准、看清。键盘大小和位置单独记。",
                              "Made for TVs: easier to aim and read from across the room. Keyboard size and position are remembered separately."))
            }
            Section {
                Toggle(tr("独立中文", "Independent Chinese"), isOn: $model.directChinese)
            } footer: {
                FooterText(tr("默认用系统拼音。打开后切到「中」，滑动或点拼音，点汉字或按空格确认。退格可改选。独立中文只记常打的句子，不学用词，不记日常滑动。",
                              "Off by default. Switch to 中, swipe or type Pinyin, then select Chinese text or press Space. Backspace reopens the choices. This mode remembers frequent phrases but doesn't learn words or record everyday swipes."))
            }
            if model.trusted { permissionSection }
            Section {
                Toggle(tr("自动学习用词", "Learn my words"), isOn: $model.wordLearning)
                HStack {
                    Text(tr("已学 \(model.learnedCount) 个词和句子", "\(model.learnedCount) words and phrases learned"))
                    Spacer()
                    Button(tr("清除…", "Clear…")) { model.host?.clearLearnedWords(); model.refresh() }.disabled(model.learnedCount == 0)
                }
                Toggle(tr("记录日常滑动", "Record everyday swipes"), isOn: $model.daily)
                HStack {
                    Text(tr("本机已记 \(model.dailyCount) 笔", "\(model.dailyCount) swipes recorded on this Mac"))
                    Spacer()
                    Button(tr("打开文件夹", "Open folder")) { model.host?.openDailyFolder() }
                    Button(tr("删除全部…", "Delete all…")) { model.host?.deleteDaily(); model.refresh() }.disabled(model.dailyCount == 0)
                }
                Button(tr("打开测试平台…", "Open test bench…")) { model.host?.openTestBench() }
            } header: {
                Text(tr("数据", "Data"))
            } footer: {
                FooterText(tr("学到的词只存在本机：从你点的候选、改正、选的系统候选里学常用词（英文也会学词表里没有的词，如人名，见过两次才用），让它们排得更前。"
                              + "中文还会记住打过的整句，再打开头时补全剩下的部分，打过两次才写进文件，在菜单栏的“常打的句子”里可以单独关掉。密码框里不学。"
                              + "日常记录也只存在本机，用来改进识别：只记滑动的轨迹和推断的答案，不记点击的键、密码框里的输入、罕见词（人名等）、App、前后文字和时间。",
                        "Learned words stay on this Mac: the keyboard learns words you use from the candidates you tap, your corrections and the system candidates you pick (in English also words missing from its list, such as names, once seen twice) and ranks them higher. "
                        + "It also remembers whole Chinese phrases and offers the rest when you start one again. A phrase is saved to disk once you have typed it twice, and Frequent Phrases in the menu bar menu turns this off. Nothing is learned in password fields. "
                        + "Everyday recording also stays on this Mac and is used to improve recognition. It keeps only swipe paths and the inferred words — never tapped keys, input in password fields, rare words (such as names), the app, surrounding text or the time."))
            }
        }
        .formStyle(.grouped)
        // 固定高度，内容多时在窗口里滚动（全部展开时比 1080 pt 高的屏幕还高，随内容变高会超出屏幕）。
        .frame(width: 520, height: 720)
    }

    private var permissionSection: some View {
        Section {
            HStack {
                Image(systemName: model.trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(model.trusted ? .green : .orange)
                Text(model.trusted ? tr("辅助功能：已授权", "Accessibility: allowed") : tr("辅助功能：未授权", "Accessibility: not allowed"))
                Spacer()
                if !model.trusted { Button(tr("授权…", "Allow…")) { model.requestAccessibility() } }
            }
            if !model.trusted {
                Text(tr("SwipeBoard 要用辅助功能权限把字打进当前的 App、读取系统拼音的候选、检测全屏。点“授权…”，在系统设置里打开 SwipeBoard 的开关；打开后这里会自动变成“已授权”。",
                        "SwipeBoard needs Accessibility access to type into the current app, read the system Pinyin candidates and detect full screen. Click “Allow…” and turn SwipeBoard on in System Settings; this will switch to “allowed” on its own."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text(tr("权限", "Permissions"))
        }
    }
}

/// 分组底部的说明文字：左对齐、撑满宽度（macOS 表单默认把底部文字靠右，换行后很别扭）。
private struct FooterText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(.secondary)
    }
}

/// 设置窗口（菜单栏 →“设置…”，或第一次运行没有权限时自动打开）。
final class SettingsWindow: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private var window: NSWindow?

    init(host: SettingsHost) {
        model = SettingsModel(host: host)
    }

    func open() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            w.title = tr("SwipeBoard 设置", "SwipeBoard Settings")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        model.refresh()
        model.startPolling()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    var isOpen: Bool { window?.isVisible ?? false }

    func windowWillClose(_ notification: Notification) { model.stopPolling() }
}
