import AppKit
import Carbon

/// 调试用：`SwipeBoard --probe-ime <输出文件>`。
/// 在当前前台 App 里用系统拼音打出 nihao（不上屏），记录此时屏幕上新出现的窗口属于哪个进程，
/// 并导出这些进程的辅助功能（AX）树，看能不能读到系统候选窗里的候选词。最后按 Esc 取消输入。
enum IMEProbe {
    static func run(output: String, inputSource: InputSourceGuard, sink: EventTextSink) {
        var log = ""
        func windows() -> [[String: Any]] {
            (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        }
        func key(_ w: [String: Any]) -> String {
            "\(w[kCGWindowOwnerPID as String] ?? 0)-\(w[kCGWindowNumber as String] ?? 0)"
        }
        let before = Set(windows().map(key))
        let front = NSWorkspace.shared.frontmostApplication
        inputSource.activate(for: .pinyin)
        // 和正式切换一样：短暂激活自己再还焦点，否则前台 App 不会马上用上拼音。
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { front?.activate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            sink.insert("nihao")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                var pids = Set<pid_t>()
                for w in windows() where !before.contains(key(w)) {
                    let pid = w[kCGWindowOwnerPID as String] as? pid_t ?? 0
                    pids.insert(pid)
                    log += "新窗口：\(w[kCGWindowOwnerName as String] ?? "?") pid \(pid) 层级 \(w[kCGWindowLayer as String] ?? "?") 位置 \(w[kCGWindowBounds as String] ?? "?")\n"
                }
                for name in ["SCIM_Extension", "CursorUIViewService", "TextInputSwitcher"] {
                    for app in NSWorkspace.shared.runningApplications where app.executableURL?.lastPathComponent == name {
                        pids.insert(app.processIdentifier)
                    }
                }
                // 也找名字里带 SCIM / Pinyin 的进程（不在 runningApplications 里的用 ps 补）。
                let ps = Process()
                ps.executableURL = URL(fileURLWithPath: "/bin/ps")
                ps.arguments = ["-axo", "pid=,comm="]
                let pipe = Pipe()
                ps.standardOutput = pipe
                try? ps.run()
                // 先读完再等退出，否则输出超过管道缓冲区会互相卡住。
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                ps.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                for line in text.split(separator: "\n") where line.contains("SCIM") || line.contains("CursorUIViewService") {
                    if let pid = pid_t(line.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") { pids.insert(pid) }
                }
                // 这些进程在屏幕上的所有窗口（不管是不是新出现的）。
                for w in windows() where pids.contains(w[kCGWindowOwnerPID as String] as? pid_t ?? 0) {
                    log += "窗口：\(w[kCGWindowOwnerName as String] ?? "?") 层级 \(w[kCGWindowLayer as String] ?? "?") 位置 \(w[kCGWindowBounds as String] ?? "?")\n"
                }
                for pid in pids.sorted() {
                    var wins: CFTypeRef?
                    let err = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &wins)
                    log += "pid \(pid) AXWindows：错误码 \(err.rawValue)，数量 \((wins as? [AXUIElement])?.count ?? -1)\n"
                }
                for pid in pids.sorted() {
                    log += "\n== pid \(pid) 的 AX 树\n"
                    dump(AXUIElementCreateApplication(pid), depth: 0, into: &log)
                }
                // 取消输入。
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: down)
                    e?.post(tap: .cghidEventTap)
                }
                try? log.write(toFile: output, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
    }

    private static func dump(_ el: AXUIElement, depth: Int, into log: inout String) {
        guard depth < 10 else { return }
        func attr(_ name: String) -> String? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
            if let s = v as? String { return s.isEmpty ? nil : s }
            if let n = v as? NSNumber { return n.stringValue }
            return nil
        }
        let parts = ["AXRole", "AXSubrole", "AXTitle", "AXValue", "AXDescription", "AXIdentifier"].compactMap { n in
            attr(n).map { "\(n.dropFirst(2))=\($0.prefix(80))" }
        }
        log += String(repeating: "  ", count: depth) + parts.joined(separator: " ") + "\n"
        var children: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
           let arr = children as? [AXUIElement] {
            for c in arr.prefix(60) { dump(c, depth: depth + 1, into: &log) }
        }
    }
}
