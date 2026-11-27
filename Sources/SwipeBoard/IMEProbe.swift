import AppKit
import Carbon

/// 调试用：`SwipeBoard --probe-ime <输出文件>`。
/// 在当前前台 App 里用系统拼音打出 nihao，用 SystemCandidates 读候选，再选中第 1 个，
/// 最后读焦点输入框的内容，确认选中的字真的上屏了。结果写到输出文件。
enum IMEProbe {
    static func run(output: String, inputSource: InputSourceGuard, sink: EventTextSink) {
        var log = ""
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        log += "前台：\(front.localizedName ?? "?") \(front.bundleIdentifier ?? "")\n"
        inputSource.activate(for: .pinyin)
        // 和正式切换一样：短暂激活自己再还焦点，否则前台 App 不会马上用上拼音。
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { front.activate() }

        let q = DispatchQueue(label: "probe")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            log += "输入前：\(focusedValue(pid: front.processIdentifier) ?? "（读不到）")\n"
            sink.insert("nihao")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                q.async {
                    let snap = SystemCandidates.read(pid: front.processIdentifier)
                    log += "读到候选：\(snap?.titles.prefix(10).joined(separator: " ") ?? "（没读到）")\n"
                    if let snap, let first = snap.firstButton {
                        let err = AXUIElementPerformAction(first, kAXPressAction as CFString)
                        log += "按第 1 个候选：结果码 \(err.rawValue)\n"
                    } else {
                        // 读不到就按空格上屏，免得留下未完成的输入。
                        sink.insert(" ")
                    }
                    Thread.sleep(forTimeInterval: 0.6)
                    log += "选中后：\(focusedValue(pid: front.processIdentifier) ?? "（读不到）")\n"
                    try? log.write(toFile: output, atomically: true, encoding: .utf8)
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            }
        }
    }

    /// 前台 App 焦点输入框的内容（取最后 30 个字符）。
    private static func focusedValue(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused else { return nil }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXValueAttribute as CFString, &v) == .success,
              let s = v as? String else { return nil }
        return String(s.suffix(30))
    }
}
