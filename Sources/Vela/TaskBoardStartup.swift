import Foundation
import EventCore
import TaskBoard

/// 启动时把看板接上(ADR-0024 4.6 第 6 条):补发失败事件 → 看板从头重放 → 等重放完成。
/// run 返回之后看板就是「从头把事件喂一遍」的结果;第 6 步两类 agent 的适配器必须在 run 返回之后才接上取事件,
/// 入口最后才开始收新事件。组装根持有跑它的那个 Task,要等就 await 它的 value。
enum TaskBoardStartup {
    /// 补发的失败事件写的原因(TaskFailureReason.processRestart 的写法)
    static let restartReason = "processRestart"

    struct Outcome: Sendable {
        /// 补发了失败事件的任务号
        let reissued: [String]
        /// 重放时套不上、被跳过的事件(看板是新建的,这些都出自这一遍重放)
        let rejections: [TaskBoardRejection]
        /// 重放等到的那一条序号(接上时看板最后一条读得出的投递;没有投递为 0)
        let replayedThrough: Int
    }

    /// 按顺序:先补发上次没跑完的任务的失败事件,再把看板接上从 0 重放,等它处理到接上时的最后一条。
    /// 补发要在看板接上之前写进日志库——投递记录写库时就按路由生成,重放的那一遍才包含它们,
    /// 卡停在「失败」,之前走过的步骤都还在。
    @discardableResult
    static func run(hub: EventHub, board: TaskBoard, onProblem: @escaping EventHub.ProblemHandler) async -> Outcome {
        guard let store = await hub.store else {
            await hub.connect(TaskBoardNode(board: board, progress: TaskBoardNodeProgress()), start: .replay(from: 0))
            return Outcome(reissued: [], rejections: [], replayedThrough: 0)  // 接不上,hub 已报错
        }
        var reissued: [String] = []
        do {
            for taskID in try UnfinishedTasks.find(in: store, onProblem: onProblem)
            where await hub.receive(restartFailure(taskID), from: BuiltinRoutes.appSource) != nil {
                reissued.append(taskID)
            }
        } catch {
            onProblem(.error("启动时查没跑完的任务失败,这次不补发失败事件:\(error)", area: .storage))
        }
        let target = lastReadableDelivery(store, onProblem: onProblem)
        let progress = TaskBoardNodeProgress()
        await hub.connect(TaskBoardNode(board: board, progress: progress), start: .replay(from: 0))
        await progress.waitUntilHandled(through: target)
        return Outcome(reissued: reissued, rejections: board.rejections, replayedThrough: target)
    }

    /// 接上时看板最后一条读得出的投递的序号。读不出的事件取件循环不交给节点(hub 自己报错跳过),
    /// 拿它当终点会一直等不到,所以从后往前找第一条读得出的。
    private static func lastReadableDelivery(_ store: EventStore, onProblem: EventHub.ProblemHandler) -> Int {
        do {
            for delivery in try store.deliveries(for: TaskBoardNode.nodeID).reversed()
            where try !store.events(in: delivery.seq...delivery.seq).events.isEmpty {
                return delivery.seq
            }
        } catch {
            onProblem(.error("启动时读看板的投递记录失败,不等看板重放完成:\(error)", area: .storage))
        }
        return 0
    }

    /// 一件没跑完的任务的补发失败事件。id 按任务号定:万一同一个任务号再补一次,hub 按 (来源, id) 去重
    static func restartFailure(_ taskID: String) -> SourceEvent {
        SourceEvent(id: "restart-failed:\(taskID)", type: "task.failed", subject: taskID,
                    summary: "进程重启,任务没跑完",
                    body: .object(["reason": .string(restartReason), "detail": .string("进程重启时任务还没跑完")]))
    }

    /// 重放时被跳过的事件怎么提示:每条在重放时已由 hub 记了警告日志;这里只把「上次提示过的序号」之后新出现的
    /// 汇总成一条错误,启动后弹一次——历史上的坏事件不会每次启动都弹。
    /// notifiedThrough 大于这次重放到的序号,说明日志库换过(序号从头算),按没提示过处理。
    /// 返回要弹的问题(没有新的为 nil)与新的「已提示到」序号。
    static func rejectionSummary(_ rejections: [TaskBoardRejection], notifiedThrough: Int, replayedThrough: Int)
        -> (problem: EventCoreProblem?, notifiedThrough: Int) {
        let floor = notifiedThrough > replayedThrough ? 0 : notifiedThrough
        let fresh = rejections.filter { $0.seq > floor }.sorted { $0.seq < $1.seq }
        guard let last = fresh.last else { return (nil, floor) }
        let seqs = fresh.prefix(5).map { String($0.seq) }.joined(separator: "、") + (fresh.count > 5 ? "…" : "")
        let problem = EventCoreProblem.error(
            "任务看板有 \(fresh.count) 条任务事件套不上,已跳过(序号 \(seqs)),相关的卡可能缺步骤或停错列,详情见日志",
            area: .node)
        return (problem, last.seq)
    }
}

/// 「有 task.<kind>、没有结果事件」的任务号(ADR-0024 4.6 第 6 条):判断在组装根,EventCore 只给查询。
enum UnfinishedTasks {
    /// 只看上次进程留下的事件(序号不大于启动界线,ADR-0023 第 10 节第 5 条):本次启动新写的派活不算没跑完。
    static func find(in store: EventStore, onProblem: EventHub.ProblemHandler = { _ in }) throws -> [String] {
        try find(in: store.events(in: 0...store.startupBoundary), onProblem: onProblem)
    }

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
