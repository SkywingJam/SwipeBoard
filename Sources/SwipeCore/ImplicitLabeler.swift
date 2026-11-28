import Foundation
import CoreGraphics

/// 从日常使用的操作推断每一笔滑动的正确答案（隐式标注），给日常记录用。不依赖界面，自检里可以直接测。
///
/// 规则：
/// - 点了候选：答案就是点的那个（picked）。
/// - 滑完接着打空格、标点、回车、数字、字母或下一笔：首选被接受（accepted）。
/// - 滑完马上退格（整个词删掉）：这一笔被否定，等后面的结果——
///   - 重滑一笔并被接受：被否定的笔答案是重滑出来的词（reswiped）；
///   - 手打字母再打空格或标点：答案是手打的词（typed）。
/// - 移动光标、滑动删词、撤销、切换语言、在键盘外点鼠标、收起键盘：前后关系不可靠，未定的笔全部丢弃。
///
/// 注意：accepted 只说明用户没改，认错了没发现的也会算进来；而且只有认对的才会被接受，用来评测会把准确率估高。
public final class ImplicitLabeler {
    public enum Source: String { case accepted, picked, reswiped, typed }

    public struct Labeled {
        /// 这一笔是第几笔滑动（从 0 开始），App 用它对上滑动时记下的其他信息（如是不是密码框）。
        public let id: Int
        public let points: [CGPoint]
        public let times: [Double]
        public let language: String
        public let candidates: [String]
        public let label: String
        /// 答案拆成的词或拼音单元（知道时）。
        public let units: [String]?
        public let source: Source
    }

    public var onLabeled: ((Labeled) -> Void)?

    enum LearningEvidence {
        case confirmed(String, [String]?)
        case deleted(String, [String]?)
        case typed(String)
        case boundary
    }
    // 和日常记录分开。同一次改正可能标注多笔，只给个人词库记一次。
    var onLearningEvidence: ((LearningEvidence) -> Void)?
    var tracksStandaloneTyping: Bool { onLearningEvidence != nil }
    private(set) var revision = 0

    private struct Stroke {
        let id: Int
        let points: [CGPoint]
        let times: [Double]
        let language: String
        let candidates: [SwipeCandidate]
        var label: String
        var source: Source

        var units: [String]? {
            candidates.first { $0.text.lowercased() == label.lowercased() }?.units
        }
    }

    private var nextID = 0
    /// 最近一笔，还没确定是否被接受。
    private var pending: Stroke?
    /// 被退格否定、等待重滑或手打结果的笔。
    private var rejected: [Stroke] = []
    /// 否定之后手打的字母。
    private var typed = ""

    public init() {}

    /// 下一笔滑动的编号（App 在滑动事件到来时用它记下附加信息）。
    public var upcomingID: Int { nextID }

    public func handle(_ e: InputEvent) {
        revision &+= 1
        switch e {
        case let .stroke(points, times, language, candidates, committed):
            guard let committed else { return }
            if tracksStandaloneTyping, rejected.isEmpty { finishTyping() }
            accept()
            if let r = rejected.first, r.language != language { dropAll() }
            pending = Stroke(id: nextID, points: points, times: times, language: language,
                             candidates: candidates, label: committed, source: .accepted)
            nextID += 1
            typed = ""
        case let .pick(_, text):
            if pending != nil { pending?.label = text; pending?.source = .picked }
        case let .tap(key, _, _):
            tap(key)
        case .cursor, .deleteWords, .undo, .redo, .language, .contextBreak, .predict:
            dropAll()
        }
    }

    private func tap(_ key: String) {
        switch key {
        case "⇧": return
        case "⌫":
            if let p = pending {
                // 滑完马上退格：整个词被删掉（InputController 对刚滑出的词一次删整个）。
                onLearningEvidence?(.deleted(p.label, p.units))
                rejected.append(p)
                pending = nil
                typed = ""
            } else if typed.isEmpty {
                dropAll()
            } else if onLearningEvidence == nil || typed.count <= UserLexicon.maxLength {
                typed.removeLast()
            }
            return
        case "globe":
            dropAll(); return
        default: break
        }
        let ch = key.count == 1 ? key.first : nil
        if pending != nil {
            // 空格、回车、标点、数字、字母（开始下一个词）都算接受；其他键（切换符号层）不影响。
            if key == "space" || key == "⏎" || ch != nil { accept() }
        }
        guard !rejected.isEmpty || tracksStandaloneTyping else { return }
        if let ch, ch.isLetter {
            if onLearningEvidence == nil || typed.count <= UserLexicon.maxLength {
                typed.append(contentsOf: ch.lowercased())
            }
        } else if key == "space" || key == "⏎" || (ch.map { $0.isPunctuation } ?? false) {
            finishTyping()
            if key != "space", ch.map({ !InputController.continuingPunctuation.contains($0) }) ?? true {
                onLearningEvidence?(.boundary)
            }
        } else if onLearningEvidence != nil, let ch, ch.isNumber {
            // 解码器只收字母，整项含数字时不学习其中的字母片段。
            if typed.count <= UserLexicon.maxLength { typed.append(ch) }
        } else if ch != nil {
            onLearningEvidence?(.boundary)
        }
    }

    private func finishTyping() {
        if typed.isEmpty { rejected = []; return }
        onLearningEvidence?(.typed(typed))
        for var r in rejected {
            r.label = typed
            r.source = .typed
            emit(r, units: nil)
        }
        rejected = []
        typed = ""
    }

    /// 最近一笔被接受：发出它，也发出等着它的被否定的笔。
    private func accept() {
        guard let p = pending else { return }
        pending = nil
        let units = p.units
        onLearningEvidence?(.confirmed(p.label, units))
        emit(p, units: units)
        for var r in rejected {
            r.label = p.label
            r.source = .reswiped
            emit(r, units: units)
        }
        rejected = []
    }

    func acceptSystemCandidate() {
        accept()
        finishTyping()
    }

    private func emit(_ s: Stroke, units: [String]?) {
        onLabeled?(Labeled(id: s.id, points: s.points, times: s.times, language: s.language,
                           candidates: s.candidates.map(\.text), label: s.label, units: units, source: s.source))
    }

    private func dropAll() {
        pending = nil
        rejected = []
        typed = ""
        onLearningEvidence?(.boundary)
    }
}
