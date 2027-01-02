import EventCore
import Foundation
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
        /// 重放那一遍走完了;false = 中途停下(读投递记录失败、投递状态写不进)或没接上,看板可能缺卡
        let replayCompleted: Bool
        /// 本次打开日志库时的启动界线(上次进程留下的最大序号)
        let logBoundary: Int
    }

    /// 按顺序:先补发上次没跑完的任务的失败事件,再把看板接上从 0 重放,等 EventCore 回报重放那一遍结束。
    /// 补发要在看板接上之前写进日志库——投递记录写库时就按路由生成,重放的那一遍才包含它们,
    /// 卡停在「失败」,之前走过的步骤都还在。重放中途停下时报一条错误,Outcome 标未完成。
    @discardableResult
    static func run(hub: EventHub, board: TaskLedger, onProblem: @escaping EventHub.ProblemHandler) async -> Outcome {
        let store = await hub.store
        var reissued: [String] = []
        // 路由表停用(空表)时不补:补了没有收件人,同一个编号又被去重,卡会永远停在进行中。留到表好了的那次启动
        let isRouting = await !hub.routes.routes.isEmpty
        if let store, isRouting {
            do {
                // 接在原来那条派活后面(和干活 Agent 自己交回结果一样),不另起一条链:主 Agent 被它叫醒后重派的任务,
                // 根事件还是原来那句话或那个定时,来源照旧认得(ADR-0025 第 5 节)
                for task in try UnfinishedTasks.find(in: store, onProblem: onProblem)
                    where await hub.receive(restartFailure(task.taskID, round: task.round), from: BuiltinRoutes.appSource, after: task.dispatch) != nil {
                    reissued.append(task.taskID)
                }
            } catch {
                onProblem(.error("启动时查没跑完的任务失败,这次不补发失败事件:\(error)", area: .storage))
            }
        }
        let ending = await withCheckedContinuation { (continuation: CheckedContinuation<ReplayEnding, Never>) in
            Task {
                // EventCore 保证 .replay 的回报恰好一次(走完、中途停下、没接上都算)
                await hub.connect(TaskBoardNode(board: board), start: .replay(from: 0),
                                  onReplayEnded: { continuation.resume(returning: $0) })
            }
        }
        if ending == .interrupted, store != nil {
            onProblem(.error("任务看板启动时没能重放完事件日志,看板上的任务可能不全;之后的事件照常接着收", area: .storage))
        }
        return Outcome(reissued: reissued, rejections: board.rejections, replayCompleted: ending == .finished,
                       logBoundary: store?.startupBoundary ?? 0)
    }

    /// 一件没跑完的任务的补发失败事件。id 按任务号定(第二轮起带轮次):万一同一轮再补一次,hub 按 (来源, id) 去重
    static func restartFailure(_ taskID: String, round: Int = 1) -> SourceEvent {
        SourceEvent(id: "restart-failed:\(taskID)" + (round > 1 ? ":r\(round)" : ""), type: "task.failed", subject: taskID,
                    summary: "进程重启,任务没跑完",
                    body: .object(["reason": .string(restartReason), "detail": .string("Vela 退出时没做完")]))
    }

    /// 重放时被跳过的事件怎么提示:每条在重放时已由 hub 记了警告日志;这里只把「上次提示过的序号」之后新出现的
    /// 汇总成一条错误,启动后弹一次——历史上的坏事件不会每次启动都弹。
    /// notifiedThrough 是上次进程记下的,应不大于本次的启动界线;大于说明日志库换过(序号从头算),按没提示过处理。
    /// 返回要弹的问题(没有新的为 nil)与新的「已提示到」序号。只在重放走完时调用并保存,没走完的下次再算。
    static func rejectionSummary(_ rejections: [TaskBoardRejection], notifiedThrough: Int, logBoundary: Int)
        -> (problem: EventCoreProblem?, notifiedThrough: Int) {
        let floor = notifiedThrough > logBoundary ? 0 : notifiedThrough
        let fresh = rejections.filter { $0.seq > floor }.sorted { $0.seq < $1.seq }
        guard let last = fresh.last else { return (nil, floor) }
        let seqs = fresh.prefix(5).map { String($0.seq) }.joined(separator: "、") + (fresh.count > 5 ? "…" : "")
        let problem = EventCoreProblem.error(
            "任务看板有 \(fresh.count) 条任务事件套不上,已跳过(序号 \(seqs)),相关的卡可能缺步骤或停错列,详情见日志",
            area: .node)
        return (problem, last.seq)
    }
}

/// 「这一轮开了头(task.<kind> 或重新开始)、没有结果事件」的任务(ADR-0024 4.6 第 6 条):判断在组装根,EventCore 只给查询。
enum UnfinishedTasks {
    /// 一件没跑完的任务:任务号、开这一轮的那条事件(派活或重新开始;补发的失败接在它后面)、第几轮
    struct Item: Sendable, Equatable {
        let taskID: String
        let dispatch: SubscriberEvent
        var round = 1
    }

    /// 只看上次进程留下的事件(序号不大于启动界线,ADR-0023 第 10 节第 5 条):本次启动新写的派活不算没跑完。
    static func find(in store: EventStore, onProblem: EventHub.ProblemHandler = { _ in }) throws -> [Item] {
        try find(in: store.events(in: 0...store.startupBoundary), onProblem: onProblem)
    }

    /// 按任务事件的先后返回;读不出的事件报错跳过(拿不到它的任务号)。
    static func find(in result: EventQueryResult, onProblem: EventHub.ProblemHandler = { _ in }) -> [Item] {
        for unreadable in result.unreadable {
            onProblem(.error("查没跑完的任务时有一条事件读不出,已跳过(序号 \(unreadable.seq.map(String.init) ?? "未知")):\(unreadable.reason)",
                             area: .storage))
        }
        var order: [String] = []
        var known = Set<String>()
        var open: [String: Item] = [:]
        for event in result.events {
            guard let taskID = event.subject, let type = TaskEventType(event.type) else { continue }
            if case .dispatch = type, known.insert(taskID).inserted {
                order.append(taskID)
                open[taskID] = Item(taskID: taskID, dispatch: event)
            }
            if type == .progress, known.contains(taskID), let round = restartedRound(event.body) {
                open[taskID] = Item(taskID: taskID, dispatch: event, round: round)
            }
            // 往上转交的副本说的是早先那一轮,这件任务此刻可能正在新的一轮里(ADR-0044)
            if type.isResult, !isForwarded(event.body) { open[taskID] = nil }
        }
        return order.compactMap { open[$0] }
    }

    private static func isForwarded(_ body: JSON) -> Bool {
        if case .object(let fields) = body { fields["forwarded"] == .bool(true) } else { false }
    }

    /// 进度正文是「重新开始」时开的是第几轮;别的进度为 nil
    private static func restartedRound(_ body: JSON) -> Int? {
        guard case .object(let fields) = body, fields["phase"] == .string("restart"), case .number(let round)? = fields["round"] else {
            return nil
        }
        return Int(round)
    }
}
