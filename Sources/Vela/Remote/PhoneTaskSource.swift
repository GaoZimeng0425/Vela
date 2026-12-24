import AgentCore
import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import TaskBoard

/// 手机端任务看板的数据源(ADR-0036 第 3.3 节):把看板(`TaskLedger`)的卡折成 ``RemoteBridge``
/// 认的契约形状,任一张卡有变叫一次。列名用 Mac 同一份(`TaskFeedBridge.stage(...).title`),
/// 失败那句也用 Mac 现成的拼法(`TaskFeedBridge.failure(...)`)——手机不另写一版文案。
/// 停止接任务卡上那个停止按钮的同一路(`WorkerAgentPool.stopFromCard`),一步全文与那条回复的用量
/// 接会话核心同一对读法(`AgentSessions.taskStepResult` / `stepUsage`),都由组装根注入;会话记录 id
/// 从卡上取(journalID 不出 Mac)。
/// 活在进程全程(组装根持有),订阅不用手摘:退订靠看板的流终止与 deinit。
@MainActor
final class PhoneTaskSource: RemoteTaskSource {
    private let ledger: TaskLedger
    /// 卡上的停止按钮那一路(在跑的取消、排队中的拿掉;已结束的它自己也不做)
    /// 停止的入口;回 false = 干活 Agent 还没接上,停止没发出去
    private let stopTask: @MainActor (String) -> Bool
    /// 一步的工具结果全文(会话记录 id、调用 id;后台读,读不出为 nil)
    private let readStepDetail: @Sendable (String, String) async -> String?
    /// 一步那条回复的用量(同上两个号;读不出为 nil)
    private let readStepUsage: @Sendable (String, String) async -> TaskTokenUsage?
    /// 旧任务的步骤补内容,与 Mac 的卡同一份;不给就不补
    private let backfill: TaskStepBackfill?
    var onChange: (@MainActor () -> Void)?
    /// 跟看板的卡变化;deinit 摘掉(组装根整份换掉适配器时不再看旧账本)
    private var watching: Task<Void, Never>?

    init(ledger: TaskLedger,
         stop: @escaping @MainActor (String) -> Bool,
         stepDetail: @escaping @Sendable (String, String) async -> String?,
         stepUsage: @escaping @Sendable (String, String) async -> TaskTokenUsage?,
         backfill: TaskStepBackfill? = nil) {
        self.ledger = ledger
        self.stopTask = stop
        self.readStepDetail = stepDetail
        self.readStepUsage = stepUsage
        self.backfill = backfill
        let changes = ledger.cardChanges()
        watching = Task { @MainActor [weak self] in
            for await _ in changes { self?.onChange?() }
        }
        backfill?.onDrained = { [weak self] in self?.onChange?() }
    }

    isolated deinit { watching?.cancel() }

    // MARK: - RemoteTaskSource

    /// 此刻全部的卡(看板按建卡先后给),折成契约的整份。旧任务的步骤没有说明的顺手去补,补好了再推一次
    func cards() -> [Vela_Remote_V1_TaskCard] {
        ledger.allCards.map { card in
            backfill?.request(card)
            return Self.contractCard(card, fills: backfill?.fills(for: card) ?? [:])
        }
    }

    /// 停止:卡不在 → 没有这个任务号;自己和派出的整棵都已结束(完成、失败、已停止)→ 停不了;
    /// 其余照 Mac 的按钮把停止发出去(`stopFromCard`:自己结束了的停它下面那些)
    func stop(taskID: String) -> RemoteTaskStopOutcome {
        guard let card = ledger.card(taskID: taskID) else { return .noSuchTask }
        guard !card.column.isFinished || hasUnfinishedBelow(taskID) else { return .finished }
        return stopTask(taskID) ? .issued : .notReady
    }

    /// 它派出的整棵里还有没结束的;看板的记号成环走到见过的为止
    private func hasUnfinishedBelow(_ taskID: String) -> Bool {
        let children = ledger.spawnedByParent()
        var seen: Set<String> = [taskID]
        var frontier = children[taskID] ?? []
        while let next = frontier.popLast() {
            guard seen.insert(next).inserted else { continue }
            if ledger.card(taskID: next)?.column.isFinished == false { return true }
            frontier += children[next] ?? []
        }
        return false
    }

    /// 一步的全文:会话记录 id 与这一步的调用号都在卡上,按它们读;哪一段缺了都取不到
    func stepDetail(taskID: String, callID: String) async -> RemoteTaskStepDetail {
        guard let card = ledger.card(taskID: taskID) else { return .noSuchTask }
        guard let journalID = card.journalID, card.steps.contains(where: { $0.callID == callID }) else {
            return .unavailable
        }
        async let text = readStepDetail(journalID, callID)
        async let usage = readStepUsage(journalID, callID)
        guard let full = await text else { return .unavailable } // 会话记录读不出
        return .found(text: full, usage: await usage.map(Self.usage))
    }

    // MARK: - 折卡(TaskCard → 契约)

    /// 卡上的一步。动作名、说明与 Mac 的卡同一份算法(`TaskFeedBridge.step`)
    private static func step(_ step: TaskStep, fills: TaskStepBackfill.Fills) -> Vela_Remote_V1_TaskStep {
        let shown = TaskFeedBridge.step(step, fills: fills)
        return .with {
            $0.seq = Int64(step.seq)
            $0.tool = step.tool
            $0.note = shown.note
            $0.atMs = ms(step.at)
            $0.callID = shown.callID ?? "" // 空 = 不能点开
            $0.action = shown.action
            $0.detail = shown.explanation
            $0.state = switch shown.state {
            case .running: .running
            case .ok: .ok
            case .failed: .failed
            }
        }
    }

    /// 看板上的一张卡 → 契约的卡(整份,全部步进;流上的截法归服务)。version = 最后一条推动它的事件的 seq:
    /// 看板每一处改动(换列、步进、结论、失败、用量、捎话计数、经手记录)都来自一条事件,序号随之单调变大。
    /// 不用最后一笔经手的序号:一步开始只添一行、不记经手,版本不变的话手机会把它当成旧的丢掉。
    /// 旧步骤补了内容不是事件,序号不动,所以补过的卡固定多加一:比补之前新,之后来的事件序号更大、照样往上走
    static func contractCard(_ card: TaskCard, fills: TaskStepBackfill.Fills = [:]) -> Vela_Remote_V1_TaskCard {
        .with {
            $0.taskID = card.taskID
            $0.version = Int64(card.lastEventSeq) + (fills.isEmpty ? 0 : 1)
            $0.kind = card.kind ?? "" // 空 = 读不出(结果先到、没有任务事件)
            $0.instruction = card.instruction
            $0.column = column(card.column)
            $0.columnLabel = TaskFeedBridge.stage(card.column).title
            $0.worker = card.worker ?? "" // 空 = 还没人开工
            $0.dispatchedAtMs = ms(card.dispatchedAt)
            $0.startedAtMs = ms(card.startedAt)
            $0.endedAtMs = ms(card.endedAt)
            $0.steps = card.steps.map { step($0, fills: fills) }
            // 等待那一步只是展示,不算一步(同 Mac 的统计)
            $0.stepCount = Int32(card.steps.count { !TaskFeedBridge.isWait($0) })
            if let by = card.dispatchedBy { $0.dispatchedBy = by }
            if TaskFeedBridge.isWaiting(card) { $0.waiting = true }
            if card.round > 1 { $0.round = Int32(card.round) }
            $0.conclusion = card.conclusion ?? ""
            if let reason = card.failureReason {
                $0.failure = failure(reason, detail: card.failureDetail)
            } // 缺省 = 没有失败
            if let usage = card.usage { $0.usage = Self.usage(usage) } // 缺省 = 没报
            if let read = card.noticesRead { $0.noticesRead = Int32(read) }
            if let unread = card.noticesUnread { $0.noticesUnread = Int32(unread) }
            $0.handlings = card.handlings.map { handling in
                .with {
                    $0.seq = Int64(handling.seq)
                    $0.actor = handling.actor
                    $0.atMs = ms(handling.at)
                    switch handling.action {
                    case .moved(let to):
                        $0.action = .moved
                        $0.movedTo = column(to)
                        $0.text = "推到「\(TaskFeedBridge.stage(to).title)」"
                    case .stepped:
                        $0.action = .stepped
                        $0.text = "走了一步"
                    case .notice:
                        $0.action = .notice
                        $0.text = "捎话"
                    case .stop:
                        $0.action = .stop
                        $0.text = "要求停止"
                    case .undelivered:
                        $0.action = .undelivered
                        $0.text = handling.stoppedBelow > 0
                            ? "它早已结束,停掉了它派出的 \(handling.stoppedBelow) 件" : "捎话或停止没送到"
                    }
                }
            }
        }
    }

    private static func column(_ column: TaskColumn) -> Vela_Remote_V1_TaskColumn {
        switch column {
        case .dispatched: .dispatched
        case .running: .running
        case .awaitingApproval: .awaitingApproval
        case .completed: .completed
        case .failed: .failed
        case .stopped: .stopped
        }
    }

    /// 时刻 → epoch 毫秒(0 = 没有)
    private static func ms(_ at: TimeInterval?) -> Int64 {
        at.map { Int64(($0 * 1000).rounded()) } ?? 0
    }

    /// 失败:reason / 原文(.other 时)/ 补充说明,外加 Mac 拼好的那句「原因:补充说明」(卡上直接显示)
    private static func failure(_ reason: TaskFailureReason, detail: String?) -> Vela_Remote_V1_TaskFailure {
        .with {
            switch reason {
            case .stepsExhausted: $0.reason = .stepsExhausted
            case .stuck: $0.reason = .stuck
            case .approvalDenied: $0.reason = .approvalDenied
            case .error: $0.reason = .error
            case .stopped: $0.reason = .stopped
            case .processRestart: $0.reason = .processRestart
            case .truncated: $0.reason = .truncated
            case .other(let raw):
                $0.reason = .other
                $0.raw = raw // 认不得的原文
            }
            $0.detail = detail ?? ""
            $0.text = TaskFeedBridge.failure(reason, detail: detail)
        }
    }

    /// 用量,口径同 Mac(输入含命中缓存的部分);哪项没报就是缺省
    private static func usage(_ usage: TaskTokenUsage) -> Vela_Remote_V1_TokenUsage {
        .with {
            $0.input = Int64(usage.input)
            $0.output = Int64(usage.output)
            if let cached = usage.cachedInput { $0.cachedInput = Int64(cached) }
            if let reasoning = usage.reasoningOutput { $0.reasoningOutput = Int64(reasoning) }
            $0.total = Int64(usage.total)
        }
    }

    // MARK: - 组装根的装配

    /// 接线(ADR-0036 第 3.1 节):数据源适配 + 任务服务,`services` 每次起服务端时算一遍、
    /// 返回同一个服务实例——每个监听地址各起一个服务端,注册的是同一份(流注册表全机一份)。
    /// 停止接 `pool.stopFromCard(taskID:)`;一步全文与用量接 `AgentAssembly.taskActions` 里那两个
    /// 按会话记录 id + 调用号读的闭包(`sessions.taskStepResult(...)?.detail`、`sessions.stepUsage(...)`),
    /// 复用同一份,不复制逻辑。单独成函数,接线测试从这里核对(AppEnvironment 在单测里建不起来,测试直接调它)
    @MainActor
    static func wired(ledger: TaskLedger,
                      stop: @escaping @MainActor (String) -> Bool,
                      stepDetail: @escaping @Sendable (String, String) async -> String?,
                      stepUsage: @escaping @Sendable (String, String) async -> TaskTokenUsage?,
                      backfill: TaskStepBackfill? = nil
    ) -> (source: PhoneTaskSource, service: RemoteTaskService,
          services: @Sendable () -> [any RegistrableRPCService]) {
        let source = PhoneTaskSource(ledger: ledger, stop: stop, stepDetail: stepDetail, stepUsage: stepUsage, backfill: backfill)
        let service = RemoteTaskService(source: source)
        return (source, service, { [service] in [service] })
    }
}
