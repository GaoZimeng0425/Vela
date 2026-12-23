import EventCore
import Foundation
import TaskBoard

/// 任务看板的节点适配器(ADR-0024 4.6):把投递来的事件转成看板自己的值类型交给它。
/// 套不上的事件抛错——hub 把这条投递记「出错」带原因并报警告,接着取下一条(ADR-0023 第 10 节第 3 条)。
/// 接上时用 .replay(from: 0):看板从头重放,每张卡照原样重建。
struct TaskBoardNode: EventNode {
    /// 看板在路由表里的 id(ADR-0023 第 9 节第 3 条)
    static let nodeID = "board"

    let board: TaskLedger
    var id: String { Self.nodeID }

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        try board.apply(TaskBoardEvent(event))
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
