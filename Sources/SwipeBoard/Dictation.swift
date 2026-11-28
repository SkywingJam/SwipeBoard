import AppKit
import ApplicationServices

/// 语音输入键：触发听写工具（键盘本身不录音、不处理音频）。可行性记录见 docs/voice-input.md。
///
/// - macOS 听写：对前台 App 菜单里的“开始听写”执行“按下”（辅助功能，标识 `startDictation:`），再按一次结束。
///   有的 App（Chrome、Electron 系）没有这个菜单项，这时提示换用 Handy。
/// - Handy：运行 `handy --toggle-transcription`，让正在运行的 Handy 开始或停止转写。
///
/// 键盘只知道自己发过开始和停止，不知道工具的真实状态（比如工具因为没声音自己停了），所以“听写中”可能对不上；
/// 对不上时再按一次即可。
final class Dictation {
    enum Engine: String, CaseIterable {
        case system, handy
        var title: String {
            switch self {
            case .system: return tr("macOS 听写", "macOS Dictation")
            case .handy: return "Handy"
            }
        }
    }

    static let engineKey = "dictationEngine"
    static let handyBundleID = "com.pais.handy"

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
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.handyBundleID) else {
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
        case .system:
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                done(tr("先点一下要输入的文本框", "Click the text field you want to type into first")); return
            }
            let pid = front.processIdentifier
            let name = front.localizedName ?? "App"
            queue.async {
                let ok = Self.pressDictationMenuItem(pid: pid)
                DispatchQueue.main.async { [weak self] in
                    guard ok else {
                        done(tr("\(name) 的菜单里没有“开始听写”，可以在设置里换用 Handy",
                                "\(name) has no “Start Dictation” menu item — try Handy in Settings"))
                        return
                    }
                    self?.setActive(starting)
                    done(nil)
                }
            }
        }
    }

    /// 键盘收起、换了 App 等：不再显示“听写中”（不去停工具，工具自己会停或由用户停）。
    func forget() { setActive(false) }

    /// 在 App 的菜单栏里找“开始听写”菜单项并按下。先按标识 `startDictation:` 找，找不到再按标题找。
    private static func pressDictationMenuItem(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let bar: AXUIElement = attribute(app, kAXMenuBarAttribute) else { return false }
        let titles = ["开始听写", "Start Dictation"]
        var found: AXUIElement?
        func search(_ el: AXUIElement, depth: Int) {
            guard found == nil, depth < 4 else { return }
            let kids: [AXUIElement] = attribute(el, kAXChildrenAttribute) ?? []
            for k in kids {
                let id: String? = attribute(k, "AXIdentifier")
                let title: String? = attribute(k, kAXTitleAttribute)
                if id == "startDictation:" || titles.contains(where: { title?.hasPrefix($0) == true }) { found = k; return }
                search(k, depth: depth + 1)
                if found != nil { return }
            }
        }
        search(bar, depth: 0)
        guard let item = found else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    private static func attribute<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
}
