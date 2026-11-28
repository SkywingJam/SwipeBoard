import Foundation

/// 界面文字中英双语：系统首选语言是中文（任何 zh 开头的）时用中文，其他语言都用英文。
/// 每处文字直接写两种（tr("中文", "English")），不用 .strings 文件：文字不多，放在一起好对照、不会漏。
/// 调试：环境变量 SWIPEBOARD_LANG=zh / en 强制一种（截图检查用）。
/// 只翻界面；调试探针、测速的输出是给开发看的，保持中文。
enum L10n {
    static let chinese: Bool = {
        if let forced = ProcessInfo.processInfo.environment["SWIPEBOARD_LANG"] { return forced.hasPrefix("zh") }
        return Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
    }()
}

/// 按界面语言选一种写法。
func tr(_ zh: String, _ en: String) -> String { L10n.chinese ? zh : en }
