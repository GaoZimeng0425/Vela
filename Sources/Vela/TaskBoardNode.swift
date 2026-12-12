import Foundation
import EventCore
import TaskBoard

/// 任务看板的节点适配器(ADR-0024 4.6):把投递来的事件转成看板自己的值类型交给它。
/// 套不上的事件抛错——hub 把这条投递记「出错」带原因并报警告,接着取下一条(ADR-0023 第 10 节第 3 条)。
/// 接上时用 .replay(from: 0):看板从头重放,每张卡照原样重建。
struct TaskBoardNode: EventNode {
    /// 看板在路由表里的 id(ADR-0023 第 9 节第 3 条)
    static let nodeID = "board"

    let board: TaskBoard
    /// 处理到第几条:启动时等「重放完成」用
    let progress: TaskBoardNodeProgress
    var id: String { Self.nodeID }

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        defer { progress.markHandled(seq: event.seq) }  // 套不上也算处理过
        try board.apply(TaskBoardEvent(event))
    }
}

/// 看板节点处理到的最大序号,以及「等它处理到某一条」。
/// 取件循环按序号升序交付,所以处理到 N 就说明 N 之前该交的都交过了。
final class TaskBoardNodeProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var highest = 0
    private var waiters: [(seq: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func markHandled(seq: Int) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            highest = max(highest, seq)
            let (done, rest) = (waiters.filter { $0.seq <= highest }, waiters.filter { $0.seq > highest })
            waiters = rest
            return done.map(\.continuation)
        }
        ready.forEach { $0.resume() }
    }

    /// 等看板处理到 seq(含);已经处理过就立即返回
    func waitUntilHandled(through seq: Int) async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock { () -> Bool in
                guard highest < seq else { return true }
                waiters.append((seq, continuation))
                return false
            }
            if done { continuation.resume() }
        }
    }
}

extension TaskBoardEvent {
    /// 盖过章的事件 → 看板的值类型:来源、收到时刻取 hub 的章,正文转回 JSON 原文
    init(_ event: SubscriberEvent) {
        self.init(seq: event.seq, type: event.type, subject: event.subject, source: event.source,
                  recordedAt: event.recordedAt, summary: event.summary,
                  body: (try? JSONEncoder().encode(event.body)) ?? Data())
    }
}
