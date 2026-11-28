import Foundation

/// v0.2.0 把打包标识从开发时的 local.swipeboard 改成 com.skywingjam.swipeboard。设置（UserDefaults）按标识存，
/// 所以第一次以新标识启动时，把旧标识下的设置搬过来（新标识下已经有的不覆盖）。学到的词、日常记录在
/// ~/Library/Application Support/SwipeBoard/，不按标识存，不用搬。辅助功能授权搬不了，要重新授权一次。
enum SettingsMigration {
    static let oldDomain = "local.swipeboard"
    static let doneKey = "migratedFromLocalSwipeboard"

    static func run() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: doneKey) else { return }
        defer { d.set(true, forKey: doneKey) }
        guard Bundle.main.bundleIdentifier != oldDomain, let old = d.persistentDomain(forName: oldDomain) else { return }
        var moved = 0
        for (key, value) in old where !key.hasPrefix("NS") && !key.hasPrefix("Apple") && d.object(forKey: key) == nil {
            d.set(value, forKey: key)
            moved += 1
        }
        NSLog("SwipeBoard: 从 \(oldDomain) 搬了 \(moved) 项设置")
    }
}
