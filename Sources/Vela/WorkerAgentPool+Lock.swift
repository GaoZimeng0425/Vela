import EventCore
import Foundation
import Session

/// 锁屏时排队的任务(ADR-0073 决定 11–17):解锁后开工;排太久的不做;同一条定时只留最新一件
extension WorkerAgentPool {
    static let lockWaitLimit: TimeInterval = 6 * 60 * 60

    /// 只是在等解锁的任务:排队的,和名下在办的全是这种、自己在等结果的上级。防睡断言不算它们
    var awaitingUnlock: Set<String> {
        guard screen.isLocked else { return [] }
        var held = Set(waiting.filter(needsScreen).map(\.task.taskID))
        var grew = true
        while grew {
            grew = false
            for parent in suspended.keys where !held.contains(parent) {
                let open = delegations.children[parent, default: []].filter { isActive($0) }
                guard !open.isEmpty, open.allSatisfy(held.contains) else { continue }
                held.insert(parent)
                grew = true
            }
        }
        return held
    }

    /// 派活回执里补的一句;不用等解锁为 nil
    func lockNote(kind: String) -> String? {
        guard screen.isLocked, runners[kind]?.profile.usesScreen == true else { return nil }
        return "屏幕锁着,这件先排队,解锁后开工(排超过 6 小时就不做了)。"
    }

    /// 看队列之前:锁着就记下谁在等解锁;解开了,等过且排超过期限的记失败(接着做的那一轮不作废)
    func settleLockWait() {
        guard !screen.isLocked else {
            for index in waiting.indices where needsScreen(waiting[index]) { waiting[index].heldByLock = true }
            return
        }
        let deadline = now().addingTimeInterval(-Self.lockWaitLimit)
        let expired = waiting.filter { $0.heldByLock && !$0.continuation && $0.queuedAt < deadline }.map(\.task.taskID)
        for index in waiting.indices { waiting[index].heldByLock = false }
        for taskID in expired { drop(taskID, outcome: .failed(.error, detail: "屏幕一直锁着"), halt: nil) }
    }

    /// 锁屏期间同一条定时又派出一件:还在排队的旧的撤掉
    func supersedeIfLocked(_ newest: WorkerTask) {
        guard screen.isLocked, waiting.contains(where: { $0.task.taskID == newest.taskID && needsScreen($0) }) else { return }
        Task { @MainActor [weak self] in await self?.supersede(by: newest) }
    }

    private func supersede(by newest: WorkerTask) async {
        guard let schedule = await scheduleType(root: newest.rootSeq) else { return }
        let older = waiting.filter { needsScreen($0) && !$0.continuation && $0.task.resumes == nil && $0.task.rootSeq < newest.rootSeq }
        for item in older where await scheduleType(root: item.task.rootSeq) == schedule {
            drop(item.task.taskID, outcome: .failed(.stopped, detail: "锁屏期间这条定时又到点了,只做最新的一次"),
                 halt: .stopped)
        }
    }

    /// 这件任务的源头是哪条定时;不是定时引起的为 nil
    private func scheduleType(root: Int) async -> String? {
        await eventsUnderRoot(root).first { $0.seq == root && $0.type.hasPrefix("schedule.") }?.type
    }

    private func needsScreen(_ item: Waiting) -> Bool {
        runners[item.task.kind]?.profile.usesScreen == true
    }

    /// 排队中的拿掉、交结果;已经不在队里就什么都不做
    private func drop(_ taskID: String, outcome: WorkerTaskResult.Outcome, halt: Halt?) {
        guard let index = waiting.firstIndex(where: { $0.task.taskID == taskID }) else { return }
        let removed = waiting.remove(at: index)
        forwardUnread(taskID, removed.notices)
        remember(removed.task, sessionID: removed.task.resumes, halt: halt)
        let unread = removed.notices.filter { !$0.id.hasPrefix(Self.resultMessagePrefix) }.count
        emitResult(removed.task, handle: removed.dispatch,
                   result: WorkerTaskResult(outcome: outcome, journalID: removed.task.resumes, noticesRead: 0,
                                            noticesUnread: unread))
    }
}
