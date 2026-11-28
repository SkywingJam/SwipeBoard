import AppKit
import ApplicationServices

/// 语音输入键：触发听写工具（键盘本身不录音、不处理音频）。可行性记录见 docs/voice-input.md。
///
/// - macOS 听写：对前台 App 菜单里的“开始听写”执行“按下”（辅助功能，标识 `startDictation:`）；
///   听写中这一项变成“停止听写”（`stopDictation:`），再按它结束。
///   有的 App（Chrome、Electron 系）没有这个菜单项，这时提示换用 Handy。
/// - Handy：运行 `handy --toggle-transcription`，让正在运行的 Handy 开始或停止转写。
/// - Wispr Flow：模拟按一次它的“免手持”快捷键（从它的配置文件读，见 WisprShortcut），按一次开始、再按一次结束。
///   2026-11-28 用户在场实测：右Control+Option+D，TextEdit 里打出了说的话。
///
/// 键盘不知道工具的真实状态（工具自己因为没声音停了、用户用别的办法停了），“听写中”可能对不上；对不上时再按一次：
/// macOS 听写每次按下都按菜单里最新的那一项（开始或停止）来，会自己纠正；Handy 只能按发过的开始、停止算。
final class Dictation {
    enum Engine: String, CaseIterable {
        case system, handy, wispr
        var title: String {
            switch self {
            case .system: return tr("macOS 听写", "macOS Dictation")
            case .handy: return "Handy"
            case .wispr: return "Wispr Flow"
            }
        }
    }

    static let engineKey = "dictationEngine"
    /// 调试：上一次按菜单项的结果码（0 是成功）。
    static var lastPressResult: Int32 = 0
    static let handyBundleID = "com.pais.handy"
    /// 调试：SWIPEBOARD_FAKE_NO_HANDY=1 时当作没装（检查设置里的提示）。
    static var handyInstalled: Bool {
        ProcessInfo.processInfo.environment["SWIPEBOARD_FAKE_NO_HANDY"] == nil
            && NSWorkspace.shared.urlForApplication(withBundleIdentifier: handyBundleID) != nil
    }
    static var handyRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: handyBundleID).isEmpty }
    static let wisprBundleID = "com.electron.wispr-flow"
    static var wisprInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: wisprBundleID) != nil }
    static var wisprRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: wisprBundleID).isEmpty }
    /// Wispr Flow 设了“免手持”快捷键（没设时只能按住它自己的键说话，键盘触发不了）。
    static var wisprHandsFreeSet: Bool { WisprShortcut.handsFree() != nil }

    var engine: Engine {
        get { Engine(rawValue: UserDefaults.standard.string(forKey: Self.engineKey) ?? "") ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.engineKey); setActive(false) }
    }

    /// 是否在听写（按我们发过的开始 / 停止算）。
    private(set) var active = false
    /// 状态变了（键盘用它改麦克风键的样子）。
    var onChange: ((Bool) -> Void)?
    private let queue = DispatchQueue(label: "SwipeBoard.Dictation")

    private func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        onChange?(on)
    }

    /// 开始或停止听写。失败时 done 收到给用户看的原因。
    func toggle(done: @escaping (String?) -> Void) {
        let starting = !active
        switch engine {
        case .handy:
            guard Self.handyInstalled, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.handyBundleID) else {
                done(tr("没有安装 Handy", "Handy isn't installed")); return
            }
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: Self.handyBundleID).isEmpty else {
                done(tr("Handy 没在运行，先打开它", "Handy isn't running — open it first")); return
            }
            let exe = url.appendingPathComponent("Contents/MacOS/handy")
            queue.async {
                let p = Process()
                p.executableURL = exe
                p.arguments = ["--toggle-transcription"]
                let ok = (try? p.run()) != nil
                if ok { p.waitUntilExit() }
                DispatchQueue.main.async { [weak self] in
                    guard ok, p.terminationStatus == 0 else { done(tr("Handy 没有响应", "Handy didn't respond")); return }
                    self?.setActive(starting)
                    done(nil)
                }
            }
        case .wispr:
            guard Self.wisprInstalled else { done(tr("没有安装 Wispr Flow", "Wispr Flow isn't installed")); return }
            guard Self.wisprRunning else { done(tr("Wispr Flow 没在运行，先打开它", "Wispr Flow isn't running — open it first")); return }
            guard Self.wisprHandsFreeSet else {
                done(tr("先在 Wispr Flow 里设一个“免手持”快捷键", "Set a hands-free shortcut in Wispr Flow first")); return
            }
            queue.async {
                WisprShortcut.press()
                DispatchQueue.main.async { [weak self] in
                    self?.setActive(starting)
                    done(nil)
                }
            }
        case .system:
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                done(tr("先点一下要输入的文本框", "Click the text field you want to type into first")); return
            }
            let pid = front.processIdentifier
            let name = front.localizedName ?? "App"
            let stopping = active
            queue.async {
                let state = Self.pressDictationMenuItem(pid: pid, stop: stopping)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard let nowActive = state else {
                        done(tr("\(name) 的菜单里没有“开始听写”，可以在设置里换用 Handy",
                                "\(name) has no “Start Dictation” menu item — try Handy in Settings"))
                        return
                    }
                    self.setActive(nowActive)
                    done(nil)
                }
            }
        }
    }

    /// 键盘收起、换了 App 等：不再显示“听写中”（不去停工具，工具自己会停或由用户停）。
    func forget() { setActive(false) }

    /// 调试（--probe-dictation-menu）：在 pid 的菜单里找“开始听写”，报告找到的路径、标题、标识、是否可用。不按。
    static func describeDictationMenu(pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let bar: AXUIElement = attribute(app, kAXMenuBarAttribute) else { return "读不到菜单栏" }
        var out: [String] = []
        func search(_ el: AXUIElement, depth: Int, path: String) {
            guard depth < 4 else { return }
            let kids: [AXUIElement] = attribute(el, kAXChildrenAttribute) ?? []
            for k in kids {
                let id: String? = attribute(k, "AXIdentifier")
                let title: String? = attribute(k, kAXTitleAttribute)
                let p = path + "/" + (title ?? "?")
                if id?.lowercased().contains("dictation") == true || title?.contains("听写") == true || title?.contains("Dictation") == true {
                    let enabled: Bool? = attribute(k, kAXEnabledAttribute)
                    out.append("\(p)  标识=\(id ?? "-")  可用=\(enabled.map { "\($0)" } ?? "?")")
                }
                search(k, depth: depth + 1, path: p)
            }
        }
        search(bar, depth: 0, path: "")
        return out.isEmpty ? "没找到听写相关的菜单项" : out.joined(separator: "\n")
    }

    /// 听写菜单项：没在听写时是“开始听写”（`startDictation:`），听写中是“停止听写”（`stopDictation:`），
    /// 停下后有时显示“取消听写”（也是 `stopDictation:`）。
    private static func isDictationItem(_ el: AXUIElement) -> Bool? {
        let id: String? = attribute(el, "AXIdentifier")
        let title: String? = attribute(el, kAXTitleAttribute)
        if id == "startDictation:" || ["开始听写", "Start Dictation"].contains(where: { title?.hasPrefix($0) == true }) { return true }
        if id == "stopDictation:" || ["停止听写", "取消听写", "Stop Dictation", "Cancel Dictation"].contains(where: { title?.hasPrefix($0) == true }) {
            return false
        }
        return nil
    }

    /// 按下听写菜单项，返回按完之后是否在听写；找不到菜单项或按不动返回 nil。
    ///
    /// 菜单项的标题只在菜单打开时刷新，直接读会读到过时的（2026-11-29 在 TextEdit 实测：听写停了很久，菜单里还是
    /// “取消听写”，这时按下去发的是“停止”，听写开不起来）。但打开菜单又会打断正在进行的听写。所以：
    /// - 开始（stop 为 false）：先打开它所在的菜单（如“编辑”）让 App 刷新，再按最新的“开始听写”（菜单一闪而过）。
    /// - 停止（stop 为 true）：不打开菜单，直接按“停止听写”（听写进行中这一项是最新的，实测能停下）。
    private static func pressDictationMenuItem(pid: pid_t, stop: Bool) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let bar: AXUIElement = attribute(app, kAXMenuBarAttribute) else { return nil }
        let barItems: [AXUIElement] = attribute(bar, kAXChildrenAttribute) ?? []
        // 菜单栏项 → 菜单 → 菜单项。
        func items(of barItem: AXUIElement) -> [AXUIElement] {
            let menus: [AXUIElement] = attribute(barItem, kAXChildrenAttribute) ?? []
            return menus.flatMap { (attribute($0, kAXChildrenAttribute) as [AXUIElement]?) ?? [] }
        }
        guard let barItem = barItems.first(where: { items(of: $0).contains { isDictationItem($0) != nil } }) else { return nil }
        func press(_ item: AXUIElement) -> Bool {
            let r = AXUIElementPerformAction(item, kAXPressAction as CFString)
            lastPressResult = r.rawValue
            return r == .success
        }
        if stop {
            guard let item = items(of: barItem).first(where: { isDictationItem($0) == false }) else {
                return false  // 菜单里已经是“开始听写”：听写早就停了
            }
            return press(item) ? false : nil
        }
        AXUIElementPerformAction(barItem, kAXPressAction as CFString)
        guard let item = items(of: barItem).first(where: { isDictationItem($0) != nil }), let starts = isDictationItem(item) else {
            if let menu = (attribute(barItem, kAXChildrenAttribute) as [AXUIElement]?)?.first {
                AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            }
            return nil
        }
        return press(item) ? starts : nil
    }

    /// 调试：当作正在听写（探针用来停掉别处开着的听写）。
    func assumeActive() { active = true }

    private static func attribute<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
}
