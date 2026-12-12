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

/// 启动时把看板接上(ADR-0024 4.6 第 6 条):补发失败事件 → 看板从头重放。
/// 两类 agent 的适配器(第 6 步)接在这之后取事件,入口最后才开始收新事件。
enum TaskBoardStartup {
    /// 补发的失败事件写的原因(TaskFailureReason.processRestart 的写法)
    static let restartReason = "processRestart"

    /// 按顺序:先补发上次没跑完的任务的失败事件,再把看板接上从 0 重放——重放读到这些失败事件,卡就停在「失败」,
    /// 之前走过的步骤都还在。补发要在看板重放之前写进日志库,重放的那一遍才包含它们。
    /// 返回补发了哪些任务号。
    @discardableResult
    static func run(hub: EventHub, board: TaskBoard, onProblem: @escaping EventHub.ProblemHandler) async -> [String] {
        var reissued: [String] = []
        if let store = await hub.store {
            do {
                let unfinished = try UnfinishedTasks.find(in: store.events(ofType: "task.*"), onProblem: onProblem)
                for taskID in unfinished where await hub.receive(restartFailure(taskID), from: BuiltinRoutes.appSource) != nil {
                    reissued.append(taskID)
                }
            } catch {
                onProblem(.error("启动时查没跑完的任务失败,这次不补发失败事件:\(error)", area: .storage))
            }
        }
        await hub.connect(TaskBoardNode(board: board), start: .replay(from: 0))
        return reissued
    }

    /// 一件没跑完的任务的补发失败事件。id 按任务号定:万一同一个任务号再补一次,hub 按 (来源, id) 去重
    static func restartFailure(_ taskID: String) -> SourceEvent {
        SourceEvent(id: "restart-failed:\(taskID)", type: "task.failed", subject: taskID,
                    summary: "进程重启,任务没跑完",
                    body: .object(["reason": .string(restartReason), "detail": .string("进程重启时任务还没跑完")]))
    }
}

/// 「有 task.<kind>、没有结果事件」的任务号(ADR-0024 4.6 第 6 条):判断在组装根,EventCore 只给查询。
enum UnfinishedTasks {
    /// 按任务事件的先后返回;读不出的事件报错跳过(拿不到它的任务号)。
    static func find(in result: EventQueryResult, onProblem: EventHub.ProblemHandler = { _ in }) -> [String] {
        for unreadable in result.unreadable {
            onProblem(.error("查没跑完的任务时有一条事件读不出,已跳过(序号 \(unreadable.seq.map(String.init) ?? "未知")):\(unreadable.reason)",
                             area: .storage))
        }
        var dispatched: [String] = []
        var seen = Set<String>()
        var finished = Set<String>()
        for event in result.events {
            guard let taskID = event.subject, let type = TaskEventType(event.type) else { continue }
            if case .dispatch = type, seen.insert(taskID).inserted { dispatched.append(taskID) }
            if type.isResult { finished.insert(taskID) }
        }
        return dispatched.filter { !finished.contains($0) }
    }
}
