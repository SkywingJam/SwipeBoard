import Foundation
import SwipeCore

func runLearningReplay(paths: [String], context: Bool, pairs: Bool, trace: Set<String>) throws -> Bool {
    let sessionsData = loadSessions(paths)
    let (strokes, files) = (sessionsData.strokes, sessionsData.files)
    let decoders = try Recognizers.load(includeOld: false).decoder
    let model = UserLexicon()
    let wordOnly = UserLexicon()
    var session: Int?
    var sessions = 0
    var predictions = (total: 0, baseTop1: 0, pairTop1: 0, baseTop3: 0, pairTop3: 0, changed: 0)
    var totals: [String: (strokes: Int, off: Int, on: Int, improved: Int, regressed: Int)] = [:]
    var priorLabels: [String: [String: Int]] = [:]
    print("学习回放：\(files.count) 个文件，文件内按行，模型从空词库开始")
    let (baseName, modelName) = pairs ? ("只学单词", "加学词对") : ("关闭", "开启")
    for stroke in strokes {
        guard let label = stroke.label?.lowercased(), !label.isEmpty, stroke.points.count >= 2,
              let decoder = decoders[stroke.language] else { continue }
        let kind: Language.Kind = stroke.language == "EN" ? .english : .pinyin
        let units = decoder.learningUnits(for: label, units: stroke.labelUnits)
        if pairs, session != stroke.session {
            model.clear()
            wordOnly.clear()
            session = stroke.session
            sessions += 1
        }
        let ctx = context ? stroke.context : nil
        let off = decoder.recognize(stroke.points, limit: 1, context: ctx, times: stroke.times,
                                    userLexicon: pairs ? wordOnly : nil).first?.text
        let on = decoder.recognize(stroke.points, limit: 1, context: ctx, times: stroke.times, userLexicon: model).first?.text
        totals[stroke.language, default: (0, 0, 0, 0, 0)].strokes += 1
        if off == label { totals[stroke.language]?.off += 1 }
        if on == label { totals[stroke.language]?.on += 1 }
        if off != label, on == label { totals[stroke.language]?.improved += 1 }
        if off == label, on != label { totals[stroke.language]?.regressed += 1 }
        if pairs, kind == .english, let ctx, let first = units.first?.lowercased() {
            let base = decoder.nextWords(after: ctx)
            let learned = decoder.nextWords(after: ctx, userLexicon: model)
            predictions.total += 1
            if base.first == first { predictions.baseTop1 += 1 }
            if learned.first == first { predictions.pairTop1 += 1 }
            if base.contains(first) { predictions.baseTop3 += 1 }
            if learned.contains(first) { predictions.pairTop3 += 1 }
            if base != learned { predictions.changed += 1 }
        }
        if trace.contains(label) {
            let primed = UserLexicon()
            for _ in 0..<8 { primed.learn(units, in: kind) }
            let afterEight = decoder.recognize(stroke.points, limit: 1, context: ctx,
                                               times: stroke.times, userLexicon: primed).first?.text
            let seen = priorLabels[stroke.language]?[label] ?? 0
            print("  [\(stroke.language)] \(label)（前面 \(seen) 个相同标签）：\(baseName) \(off ?? "-")，\(modelName) \(on ?? "-")，单独预学 8 次 \(afterEight ?? "-")")
            priorLabels[stroke.language, default: [:]][label, default: 0] += 1
        }
        // 当前笔先评分，答案只影响后面的笔。
        if pairs {
            wordOnly.learn(units, in: kind)
            model.learn(units, in: kind, after: ctx)
        } else {
            model.learn(units, in: kind)
        }
    }
    for lang in ["EN", "中"] {
        guard let t = totals[lang] else { print("[\(lang)] 无可评分的笔"); continue }
        print(String(format: "[%@] 首选：%@ %.1f%%（%d/%d），%@ %.1f%%（%d/%d），改对 %d，认错 %d",
                     lang, baseName, 100 * Double(t.off) / Double(t.strokes), t.off, t.strokes, modelName,
                     100 * Double(t.on) / Double(t.strokes), t.on, t.strokes, t.improved, t.regressed))
    }
    if pairs {
        let p = predictions
        print("词对回放：\(sessions) 个会话，\(p.total) 个有上一词的英文预测位置，\(p.changed) 个推荐列表改变")
        if p.total > 0 {
            print(String(format: "[EN] 下一词首位：%.1f%%（%d/%d） → %.1f%%（%d/%d），前三位：%.1f%%（%d/%d） → %.1f%%（%d/%d）",
                         100 * Double(p.baseTop1) / Double(p.total), p.baseTop1, p.total,
                         100 * Double(p.pairTop1) / Double(p.total), p.pairTop1, p.total,
                         100 * Double(p.baseTop3) / Double(p.total), p.baseTop3, p.total,
                         100 * Double(p.pairTop3) / Double(p.total), p.pairTop3, p.total))
        }
    }
    return !totals.isEmpty
}
