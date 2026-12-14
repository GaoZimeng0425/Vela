import AppKit
import Foundation

/// nspasteboard.org 约定:剪贴板管理器(Paste/Maccy/Alfred 等)见此标记跳过记录。
/// 迁移自 spike(两轮真机验证,勿改标记串)。
internal enum PasteboardMarkers {
    static let concealed = "org.nspasteboard.ConcealedType"
    static let transient = "org.nspasteboard.TransientType"
}

/// 暂存的一个剪贴板条目(类型 + 原始字节)。`data == nil` 表示该类型当时读不回来。
internal struct PasteboardEntry: Sendable, Equatable {
    let type: String
    let data: Data?
}

/// 注入前暂存的全类型快照,注入完成后用于恢复(听写高频,不能常驻污染剪贴板)。
internal struct PasteboardSnapshot: Sendable, Equatable {
    let entries: [PasteboardEntry]
}

/// 剪贴板抽象(单测 mock 世代替身):写入带隐私标记、全类型快照、恢复。
internal protocol Pasteboarding: AnyObject, Sendable {
    /// 读当前剪贴板全部类型(注入破坏前调用)
    func snapshotAllTypes() -> PasteboardSnapshot
    /// 写入文本并打 Concealed/Transient 标记;false = 写失败(回落逐字符)
    @discardableResult
    func writeConcealed(_ text: String) -> Bool
    /// 恢复到快照内容
    func restore(_ snapshot: PasteboardSnapshot)
    /// 剪贴板变更计数(每次写入 +1;用来判断用户是否在我们粘贴后自己复制过)
    var changeCount: Int { get }
}

/// 剪贴板租约:一轮连续粘贴只暂存一次用户原件,最后一次粘贴后延迟还原一次。
///
/// 流式听写每段增量都走粘贴。若每次粘贴各自「暂存 → 延迟还原」,上一次的还原会落进下一次
/// 「写剪贴板 → ⌘V」之间,⌘V 粘出用户原来的剪贴板,下一次又把中间文字当原件暂存
/// (真机:两段不同文字 + 夹带旧剪贴板)。租约把还原变成「随最后一次粘贴顺延」,
/// 竞态被结构性消除,而不是靠调时序。
internal final class PasteboardLease: @unchecked Sendable {
    /// 安排「`delayMs` 毫秒后做 `work`」。默认起后台任务真等;测试注入可控的版本,手动决定何时做
    typealias ReleaseScheduling = @Sendable (_ delayMs: UInt64, _ work: @escaping @Sendable () -> Void) -> Void

    static let sleepThenRun: ReleaseScheduling = { delayMs, work in
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(max(delayMs, 1)))
            work()
        }
    }

    private let lock = NSLock()
    private let schedule: ReleaseScheduling
    /// 用户原件;nil = 当前没有租约
    private var original: PasteboardSnapshot?
    /// 每次占用/顺延都递增,过期的还原任务据此作废
    private var generation = 0
    /// 我们最后一次写完后的变更计数;剪贴板计数与它不同 = 用户在那之后自己复制过
    private var lastWrittenCount: Int?

    init(schedule: @escaping ReleaseScheduling = PasteboardLease.sleepThenRun) {
        self.schedule = schedule
    }

    /// 粘贴前调用:作废尚未执行的还原;无租约、或用户在租约期间自己复制过时,暂存当前内容为原件。
    func acquire(_ pasteboard: any Pasteboarding) {
        lock.withLock {
            generation += 1
            if original == nil || userChanged(pasteboard) { original = pasteboard.snapshotAllTypes() }
        }
    }

    /// 写剪贴板后**立即**调用(写失败也调:clearContents 可能已改计数):记下我们这次写入后的计数。
    /// 不能等到 ⌘V 之后再记——那段约 130ms 里用户的复制会被误认成我们的写入。
    func markWritten(_ pasteboard: any Pasteboarding) {
        lock.withLock { lastWrittenCount = pasteboard.changeCount }
    }

    /// 粘贴后调用:`delay` 后还原原件——期间若再有粘贴,这次还原作废、顺延到那次之后。
    func scheduleRelease(_ pasteboard: any Pasteboarding, after delay: UInt64) {
        let ticket = lock.withLock { () -> Int in
            generation += 1
            return generation
        }
        schedule(delay) { [self] in release(ticket, pasteboard) }
    }

    /// 还原在锁内完成:与下一次 acquire 互斥,不会被它暂存成「原件」。
    /// 用户在最后一次粘贴后自己复制过:以用户的新内容为准,不还原。
    private func release(_ ticket: Int, _ pasteboard: any Pasteboarding) {
        lock.withLock {
            guard ticket == generation, let snapshot = original else { return }
            if !userChanged(pasteboard) { pasteboard.restore(snapshot) }
            original = nil
            lastWrittenCount = nil
        }
    }

    private func userChanged(_ pasteboard: any Pasteboarding) -> Bool {
        guard let lastWrittenCount else { return false }
        return pasteboard.changeCount != lastWrittenCount
    }
}

/// NSPasteboard.general 的真机薄适配。
internal final class SystemPasteboard: Pasteboarding, @unchecked Sendable {
    func snapshotAllTypes() -> PasteboardSnapshot {
        let pb = NSPasteboard.general
        let entries = (pb.types ?? []).map { type in
            PasteboardEntry(type: type.rawValue, data: pb.data(forType: type))
        }
        return PasteboardSnapshot(entries: entries)
    }

    @discardableResult
    func writeConcealed(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.string]
        types += [
            NSPasteboard.PasteboardType(PasteboardMarkers.concealed),
            NSPasteboard.PasteboardType(PasteboardMarkers.transient),
        ]
        pb.declareTypes(types, owner: nil)
        // 坑(实测):多类型写入要逐类型 setString,只写首个类型标记会丢
        guard pb.setString(text, forType: .string) else { return false }
        for t in types.dropFirst() { _ = pb.setString("", forType: t) }
        return true
    }

    var changeCount: Int { NSPasteboard.general.changeCount }

    func restore(_ snapshot: PasteboardSnapshot) {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !snapshot.entries.isEmpty else { return }
        let types = snapshot.entries.map { NSPasteboard.PasteboardType($0.type) }
        pb.declareTypes(types, owner: nil)
        for entry in snapshot.entries {
            guard let data = entry.data else { continue }
            _ = pb.setData(data, forType: NSPasteboard.PasteboardType(entry.type))
        }
    }
}
