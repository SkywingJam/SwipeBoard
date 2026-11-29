import AppKit
import SwipeCore

/// 滑动删词的目标：开始选词时的前台 App，和选区预览（读选中的文字）。
///
/// 选区变了就读一下选中的文字（等目标 App 处理完按键）。每次读都带上序号，只用最新一次的结果：
/// 前一次手势或前一次选区的迟到结果不覆盖预览。手势结束（松手或收起键盘）时调用 finish：清掉目标、作废迟到的预览，
/// 返回焦点是否还在开始时的 App，KeyboardView 据此决定删不删、取消选区的按键发不发。
final class DeleteTarget {
    /// 当前前台 App。
    private let frontPID: () -> pid_t?
    /// 读当前选中的文字（读不到给 nil）。
    private let readSelectedText: (@escaping (String?) -> Void) -> Void
    /// 延迟执行（窗口里是主线程的 asyncAfter；检查里换成手动执行）。
    private let after: (TimeInterval, @escaping () -> Void) -> Void
    private(set) var targetPID: pid_t?
    private var seq = 0

    init(frontPID: @escaping () -> pid_t?,
         readSelectedText: @escaping (@escaping (String?) -> Void) -> Void,
         after: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, f in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: f)
         }) {
        self.frontPID = frontPID
        self.readSelectedText = readSelectedText
        self.after = after
    }

    /// 接到键盘视图上：选区变了读预览，手势结束时 finish。
    func attach(to view: KeyboardView, controller: InputController) {
        view.onDeleteSelectionChange = { [weak self, weak view, weak controller] in
            guard let self else { return }
            if self.targetPID == nil { self.targetPID = self.frontPID() }
            self.seq += 1
            let seq = self.seq
            self.after(0.06) { [weak self] in
                self?.readSelectedText { text in
                    guard let self, seq == self.seq, (controller?.pendingDeleteCount ?? 0) > 0,
                          self.frontPID() == self.targetPID else { return }
                    view?.deletePreview = text
                }
            }
        }
        view.finishDeleteTarget = { [weak self] in self?.finish() ?? true }
    }

    /// 手势结束（松手或收起）：返回焦点是否还在开始选词时的 App（没开始选词算是）。清掉目标，作废还没回来的预览。
    func finish() -> Bool {
        let target = targetPID
        targetPID = nil
        seq += 1
        return target == nil || target == frontPID()
    }
}
