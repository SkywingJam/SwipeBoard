import AppKit
import SwiftUI

/// 设置窗口要读写的 App 状态（AppDelegate 实现）。菜单和设置窗口改的是同一份状态。
protocol SettingsHost: AnyObject {
    var bigScreen: BigScreenOptions { get set }
    var autoHideInFullscreen: Bool { get set }
    /// 当前模式（普通 / 大屏）下键盘宽度占屏幕宽度的比例。
    var keyboardWidth: Double { get set }
    func resetPlacement()
    var gestureAvailable: Bool { get }
    var dailyEnabled: Bool { get set }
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

    var body: some View {
        Form {
            if !model.trusted { permissionSection }
            Section("通用") {
                Picker("键盘大小", selection: $model.width) {
                    ForEach(KeyboardPanel.Placement.presets, id: \.self) { p in
                        Text("屏幕宽度 \(Int((p * 100).rounded()))%").tag(p)
                    }
                }
                if !model.widthIsPreset {
                    Text("现在的大小是拖动缩放调的，不在预设上（显示的是最接近的一档）。").font(.caption).foregroundStyle(.secondary)
                }
                Button("恢复默认大小和位置") { model.host?.resetPlacement(); model.refresh() }
                Toggle("前台 App 全屏时自动隐藏", isOn: $model.autoHide)
                VStack(alignment: .leading, spacing: 4) {
                    Text("显示 / 隐藏：⌃⌥Space、菜单栏图标"
                         + ((model.host?.gestureAvailable ?? false) ? "、四指轻点触控板" : "（四指轻点不可用：读不到触控板）"))
                    Text("把键盘拖出屏幕左右边缘，或快速往左右一甩，收起成贴边小图标；点图标展开。")
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle("大屏模式", isOn: $model.bigScreen.enabled)
                Group {
                    Toggle("光标所在的键浮起", isOn: $model.bigScreen.focus)
                    Toggle("滑动时显示实时首选", isOn: $model.bigScreen.liveTop)
                    Toggle("点键时弹出放大的字母", isOn: $model.bigScreen.popup)
                    Toggle("高对比（黑底、粗体、黄色强调）", isOn: $model.bigScreen.highContrast)
                    Picker("字号", selection: $model.bigScreen.fontScale) {
                        ForEach(BigScreenOptions.fontScales, id: \.1) { name, scale in Text(name).tag(scale) }
                    }
                    .pickerStyle(.segmented)
                }
                .disabled(!model.bigScreen.enabled)
            } header: {
                Text("大屏模式（电视）")
            } footer: {
                Text("帮你在远处对准、及早发现认错。大屏模式和普通模式各记一份键盘大小和位置（大屏默认屏幕宽度 62%）。")
            }
            if model.trusted { permissionSection }
            Section {
                Toggle("记录日常滑动", isOn: $model.daily)
                HStack {
                    Text("本机已记 \(model.dailyCount) 笔")
                    Spacer()
                    Button("打开文件夹") { model.host?.openDailyFolder() }
                    Button("删除全部…") { model.host?.deleteDaily(); model.refresh() }.disabled(model.dailyCount == 0)
                }
                Button("打开测试平台…") { model.host?.openTestBench() }
            } header: {
                Text("数据")
            } footer: {
                Text("日常记录只存在本机，用来改进识别：只记滑动的轨迹和推断的答案，不记点击的键、密码框里的输入、罕见词（人名等）、App、前后文字和时间。")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var permissionSection: some View {
        Section {
            HStack {
                Image(systemName: model.trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(model.trusted ? .green : .orange)
                Text(model.trusted ? "辅助功能：已授权" : "辅助功能：未授权")
                Spacer()
                if !model.trusted { Button("授权…") { model.requestAccessibility() } }
            }
            if !model.trusted {
                Text("SwipeBoard 要用辅助功能权限把字打进当前的 App、读取系统拼音的候选、检测全屏。点“授权…”，在系统设置里打开 SwipeBoard 的开关；打开后这里会自动变成“已授权”。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text("权限")
        }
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
            w.title = "SwipeBoard 设置"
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
