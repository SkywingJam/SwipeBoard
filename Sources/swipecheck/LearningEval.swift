import Foundation
import SwipeCore

func runLearningReplay(paths: [String], context: Bool, trace: Set<String>) throws -> Bool {
    let (strokes, _, files) = loadSessions(paths)
    let decoders = try Recognizers.load(includeOld: false).decoder
    let model = UserLexicon()
    var totals: [String: (strokes: Int, off: Int, on: Int, improved: Int, regressed: Int)] = [:]
    var priorLabels: [String: [String: Int]] = [:]
    print("学习回放：\(files.count) 个文件，文件内按行，模型从空词库开始")
    for stroke in strokes {
        guard let label = stroke.label?.lowercased(), !label.isEmpty, stroke.points.count >= 2,
              let decoder = decoders[stroke.language] else { continue }
        let kind: Language.Kind = stroke.language == "EN" ? .english : .pinyin
        let units = decoder.learningUnits(for: label, units: stroke.labelUnits)
        let ctx = context ? stroke.context : nil
        let off = decoder.recognize(stroke.points, limit: 1, context: ctx, times: stroke.times).first?.text
        let on = decoder.recognize(stroke.points, limit: 1, context: ctx, times: stroke.times, userLexicon: model).first?.text
        totals[stroke.language, default: (0, 0, 0, 0, 0)].strokes += 1
        if off == label { totals[stroke.language]?.off += 1 }
        if on == label { totals[stroke.language]?.on += 1 }
        if off != label, on == label { totals[stroke.language]?.improved += 1 }
        if off == label, on != label { totals[stroke.language]?.regressed += 1 }
        if trace.contains(label) {
            let primed = UserLexicon()
            for _ in 0..<8 { primed.learn(units, in: kind) }
            let afterEight = decoder.recognize(stroke.points, limit: 1, context: ctx,
                                               times: stroke.times, userLexicon: primed).first?.text
            let seen = priorLabels[stroke.language]?[label] ?? 0
            print("  [\(stroke.language)] \(label)（前面 \(seen) 个相同标签）：关闭 \(off ?? "-")，开启 \(on ?? "-")，单独预学 8 次 \(afterEight ?? "-")")
            priorLabels[stroke.language, default: [:]][label, default: 0] += 1
        }
        // 当前笔先评分，答案只影响后面的笔。
        model.learn(units, in: kind)
    }
    for lang in ["EN", "中"] {
        guard let t = totals[lang] else { print("[\(lang)] 无可评分的笔"); continue }
        print(String(format: "[%@] 首选：关闭 %.1f%%（%d/%d），开启 %.1f%%（%d/%d），改对 %d，认错 %d",
                     lang, 100 * Double(t.off) / Double(t.strokes), t.off, t.strokes,
                     100 * Double(t.on) / Double(t.strokes), t.on, t.strokes, t.improved, t.regressed))
    }
    return !totals.isEmpty
}
