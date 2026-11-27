import Foundation
import CoreGraphics

/// 把文字送进当前 App 的通道。App 里用模拟按键，自检里用记录器。
public protocol TextSink: AnyObject {
    func insert(_ text: String)
    func deleteBackward(_ count: Int)
    func pressReturn()
}

public enum ShiftState: Equatable {
    case off, once, locked
}

/// 键盘的输入逻辑，不依赖界面。
///
/// 只知道自己打过的字，不读目标文本框的内容，所以“自动补空格”只根据自己的历史判断。
public final class InputController {
    public private(set) var layer: Layer = .letters
    public private(set) var shift: ShiftState = .off
    public private(set) var candidates: [String] = []
    public private(set) var selectedCandidate: Int?
    /// 预留的语言列表。目前只有英文，切换键只在这里循环。
    public let languages = ["EN"]
    public private(set) var languageIndex = 0
    public var currentLanguage: String { languages[languageIndex] }

    public var onChange: (() -> Void)?

    private let sink: TextSink
    private let recognizer: SwipeRecognizer
    /// 最近一次滑动插入的词（不含前面的空格）；之后打了别的字就清空。
    private var swipedWord: String?
    /// 上一个打出的字符不是空格，下一次滑动前要补空格。
    private var lastWasWordChar = false
    private var lastShiftTap: Date?

    public init(sink: TextSink, recognizer: SwipeRecognizer) {
        self.sink = sink
        self.recognizer = recognizer
    }

    public func tap(_ key: Key, now: Date = Date()) {
        switch key.action {
        case .char(let c):
            let s = applyShift(String(c))
            // 滑完一个词再点字母或数字，是开始新词，先补空格；标点直接贴在词后。
            if swipedWord != nil, c.isLetter || c.isNumber { sink.insert(" ") }
            sink.insert(s)
            consumeShift()
            lastWasWordChar = true
            clearSwipe()
        case .space:
            sink.insert(" ")
            lastWasWordChar = false
            clearSwipe()
        case .enter:
            sink.pressReturn()
            lastWasWordChar = false
            clearSwipe()
        case .backspace:
            if let w = swipedWord {
                // 滑出来的词一次删整个，和手机键盘一致。
                sink.deleteBackward(w.count)
                lastWasWordChar = false
            } else {
                sink.deleteBackward(1)
            }
            clearSwipe()
        case .shift:
            if shift == .once, let t = lastShiftTap, now.timeIntervalSince(t) < 0.4 {
                shift = .locked
            } else {
                shift = shift == .off ? .once : .off
            }
            lastShiftTap = now
        case .toggleLayer:
            layer = layer == .letters ? .symbols : .letters
        case .globe:
            languageIndex = (languageIndex + 1) % languages.count
        }
        onChange?()
    }

    /// 一次滑动结束。points 是键盘坐标（键宽 = 1）。
    public func swipe(_ points: [CGPoint]) {
        let found = recognizer.recognize(points, limit: 3).map { applyShift($0.word) }
        guard let top = found.first else { return }
        if swipedWord != nil || lastWasWordChar { sink.insert(" ") }
        sink.insert(top)
        consumeShift()
        candidates = found
        selectedCandidate = 0
        swipedWord = top
        lastWasWordChar = true
        onChange?()
    }

    /// 点候选词：把刚滑出来的词换掉。
    public func pickCandidate(_ index: Int) {
        guard index < candidates.count, let current = swipedWord, index != selectedCandidate else { return }
        let word = candidates[index]
        sink.deleteBackward(current.count)
        sink.insert(word)
        swipedWord = word
        selectedCandidate = index
        onChange?()
    }

    /// 键盘收起时调用，下次弹出不再接着上次的状态补空格。
    public func reset() {
        clearSwipe()
        lastWasWordChar = false
        shift = .off
        layer = .letters
        onChange?()
    }

    private func clearSwipe() {
        swipedWord = nil
        candidates = []
        selectedCandidate = nil
    }

    private func applyShift(_ s: String) -> String {
        switch shift {
        case .off: return s
        case .locked: return s.uppercased()
        case .once:
            guard let f = s.first else { return s }
            return f.uppercased() + s.dropFirst()
        }
    }

    private func consumeShift() {
        if shift == .once { shift = .off }
    }
}
