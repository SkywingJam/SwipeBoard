/// 只处理滑出的拼音。先暂存同一次选字之前已经接受的笔，确认整词时不再给各笔重复加分。
struct SplitPinyinLearning {
    struct Single {
        let spelling: String
        let character: Character
    }

    private var strokes: [[String]] = []
    private var overflow = false
    var previous: Single?
    // 分两次选字的证据较弱。只在内存里记一次待重复的已知词，不保存汉字。
    private struct Match: Hashable {
        let spelling: String
        let hintIndex: Int
    }
    private var seen: Set<Match> = []
    var hasStrokes: Bool { !strokes.isEmpty }

    mutating func append(_ units: [String], lexicon: UserLexicon) {
        if strokes.count == 3 {
            flush(into: lexicon)
            overflow = true
        }
        strokes.append(units)
    }

    mutating func reset() {
        strokes.removeAll()
        previous = nil
        overflow = false
    }

    mutating func flush(into lexicon: UserLexicon) {
        for units in strokes { lexicon.learn(units, in: .pinyin) }
        reset()
    }

    /// title 必须来自本轮点选成功的系统候选。只匹配完整词条，不猜被选中的拼音前缀。
    mutating func finish(title: String?, decoder: PathDecoder, lexicon: UserLexicon) -> Single? {
        defer { flush(into: lexicon) }
        guard !overflow, let title, !title.isEmpty, !strokes.isEmpty else { return nil }
        let spelling = strokes.flatMap { $0 }.joined()
        if strokes.count > 1 {
            if title.count >= strokes.count, decoder.pinyinHintIndex(spelling, title: title) != nil {
                lexicon.learn([spelling], in: .pinyin)
                strokes.removeAll()
            }
            return nil
        }

        // 单字提示只列常用字（如 zong 的提示没有「综」），按两字合成的完整词校验。
        guard title.count == 1, let character = title.first, !spelling.isEmpty else { return nil }
        if let previous {
            let word = previous.spelling + spelling
            if let index = decoder.pinyinHintIndex(word, title: String(previous.character) + title) {
                let match = Match(spelling: word, hintIndex: index)
                if seen.remove(match) != nil {
                    lexicon.learn([word], in: .pinyin)
                } else {
                    if seen.count >= 512 { seen.removeAll() }
                    seen.insert(match)
                }
            }
        }
        return Single(spelling: spelling, character: character)
    }
}
