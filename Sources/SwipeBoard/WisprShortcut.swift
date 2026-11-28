import AppKit

/// Wispr Flow 的“免手持”快捷键：从它的配置文件读，模拟按一次（按下修饰键、按下再松开主键、松开修饰键）。
/// 配置在 ~/Library/Application Support/Wispr Flow/config.json 的 prefs.user.shortcuts：键是用“+”连起来的键码，
/// 值是功能名，免手持是 "popo"（2026-11-28 实测：用户在 Wispr 里设了 右Control + Option + D，配置里多出 "2+58+62": "popo"）。
enum WisprShortcut {
    static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Wispr Flow/config.json")

    /// 免手持快捷键的键码（按配置里的顺序），没设或读不到时为 nil。
    static func handsFree() -> [CGKeyCode]? {
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prefs = json["prefs"] as? [String: Any], let user = prefs["user"] as? [String: Any],
              let shortcuts = user["shortcuts"] as? [String: String],
              let combo = shortcuts.first(where: { $0.value == "popo" })?.key else { return nil }
        let codes = combo.split(separator: "+").compactMap { CGKeyCode(String($0)) }
        return codes.isEmpty ? nil : codes
    }

    /// 修饰键的键码 → 标志位。
    private static let modifierFlags: [CGKeyCode: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand, 56: .maskShift, 60: .maskShift,
        58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl, 63: .maskSecondaryFn,
    ]

    /// 模拟按一次免手持快捷键。返回说明（调试用）。
    @discardableResult
    static func press() -> String {
        guard let codes = handsFree() else { return "没找到免手持快捷键" }
        let mods = codes.filter { modifierFlags[$0] != nil }
        let keys = codes.filter { modifierFlags[$0] == nil }
        let src = CGEventSource(stateID: .hidSystemState)
        var flags: CGEventFlags = []
        func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap); usleep(15_000) }
        // 修饰键逐个按下（flagsChanged），再按下、松开主键，最后修饰键倒序松开。
        for m in mods {
            flags.insert(modifierFlags[m]!)
            let e = CGEvent(keyboardEventSource: src, virtualKey: m, keyDown: true)
            e?.type = .flagsChanged
            e?.flags = flags
            post(e)
        }
        for k in keys {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: k, keyDown: down)
                e?.flags = flags
                post(e)
            }
        }
        for m in mods.reversed() {
            flags.remove(modifierFlags[m]!)
            let e = CGEvent(keyboardEventSource: src, virtualKey: m, keyDown: false)
            e?.type = .flagsChanged
            e?.flags = flags
            post(e)
        }
        return "已发送 \(codes)"
    }
}
