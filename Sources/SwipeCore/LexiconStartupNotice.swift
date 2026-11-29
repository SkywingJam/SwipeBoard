/// 启动时的双语提示。界面用 L10n 选择显示哪一种。
package struct LexiconStartupNotice {
    package let title: (zh: String, en: String)
    package let recovery = (zh: "请重新下载 SwipeBoard。", en: "Please download SwipeBoard again.")

    package init(language: Language.Kind, error: Error) {
        let missing: Bool
        if let resourceError = error as? Lexicon.ResourceError, case .missing = resourceError {
            missing = true
        } else {
            missing = false
        }
        switch (language, missing) {
        case (.english, true):
            title = ("找不到英文词表 words-en", "English word list words-en is missing")
        case (.english, false):
            title = ("英文词表 words-en 损坏或无法读取", "English word list words-en is damaged or unreadable")
        case (.pinyin, true):
            title = ("中文不可用：找不到拼音词表", "Chinese Unavailable: Pinyin Word List Missing")
        case (.pinyin, false):
            title = ("中文不可用：拼音词表损坏或无法读取", "Chinese Unavailable: Pinyin Word List Damaged or Unreadable")
        }
    }
}
