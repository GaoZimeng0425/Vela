import AgentCore
import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import Session
import StatusSurface
import TaskBoard

/// 手机端放行的数据源(ADR-0036 第 3.5 节):订阅放行中心的挂出与结局,记成带递增序号的事件日志,
/// 放行流按每条流自己的位置取增量;回答按请求编号转给放行中心(与 Mac 的卡、浮窗先到者生效)。
/// 折算:问的话是放行说明第一行,命令块是第二行起(等宽显示);任务说明与类型从任务看板读,
/// 读不出说明写「读不出」、类型留空(主 Agent 的放行没有任务卡,就是这一种);
/// 两种范围(「始终允许」「本次一直同意」)照 Mac 卡拼成整句随卡下发,没有就不出那个按钮;结局文案 Mac 写好整句随卡下发。
/// 日志有上限:翻出去的增量给不出完整的,服务让流收尾、客户端重开拿首份整份。
/// 活在进程全程(组装根持有),订阅不用手摘:回调只 weak 住自己。
/// 注意:放行中心的 `onPending` / `onSettled` 是单订阅位,全机只建一个本类(经 `wired` 组装)
@MainActor
final class PhoneApprovalSource: RemoteApprovalSource {
    /// 事件日志的上限
    nonisolated static let logLimit = 512

    private let approvals: TaskCardApprover
    /// 任务卡怎么读(组装根接任务看板;测试拨成假表)
    private let taskCard: @MainActor (String) -> (instruction: String, kind: String?)?
    private let logLimit: Int
    /// 事件日志(旧 → 新),序号 1 起连续递增
    private var log: [RemoteApprovalEvent] = []
    /// 下一条事件的序号
    private var nextSequence: UInt64 = 1
    /// 此刻挂着的(照挂出先后;snapshot 用)
    private var live: [Vela_Remote_V1_ApprovalRequest] = []

    var onChange: (@MainActor () -> Void)?

    init(approvals: TaskCardApprover, logLimit: Int = PhoneApprovalSource.logLimit,
         taskCard: @escaping @MainActor (String) -> (instruction: String, kind: String?)?) {
        self.approvals = approvals
        self.logLimit = logLimit
        self.taskCard = taskCard
        approvals.onPending = { [weak self] card in self?.recordPending(card) }
        approvals.onSettled = { [weak self] card, outcome in self?.recordSettled(card, outcome) }
    }

    // MARK: - RemoteApprovalSource

    func snapshot() -> RemoteApprovalSnapshot {
        RemoteApprovalSnapshot(pending: live, sequence: nextSequence - 1)
    }

    func events(after sequence: UInt64) -> [RemoteApprovalEvent]? {
        guard let first = log.first else { return [] } // 一条都没发过:不存在缺的,算已追平
        guard first.sequence <= sequence + 1 else { return nil } // 中间翻出去了:给不出完整的增量
        return log.filter { $0.sequence > sequence }
    }

    func answer(requestID: String, decision: RemoteApprovalDecision) -> RemoteAnswerOutcome {
        let approval: Approval
        switch decision {
        case .deny: approval = .denied
        case .allow: approval = .allowed
        case .always: approval = .always
        case .conversation:
            // 卡上没带范围的给不了(契约);编号不认识的交给放行中心回「已结束」
            if live.contains(where: { $0.requestID == requestID && !$0.hasConversationScope }) {
                return .conversationNotOffered
            }
            approval = .session
        }
        switch approvals.answer(requestID: requestID, decision: approval, from: .phone) {
        case .answered: return .answered
        case .notPending: return .notPending
        case .alwaysNotOffered: return .alwaysNotOffered
        }
    }

    // MARK: - 挂出与结局

    /// 一张卡挂出来了:折成契约的 ApprovalRequest,进「在等的」表与日志
    private func recordPending(_ card: TaskCardApprover.Pending) {
        let request = Self.request(card, taskCard: taskCard)
        live.append(request)
        record(.pending(request))
    }

    /// 一张卡有了结局:出「在等的」表,折成 ApprovalResolved 记进日志
    private func recordSettled(_ card: TaskCardApprover.Pending, _ outcome: TaskCardApprover.Outcome) {
        live.removeAll { $0.requestID == card.requestID }
        record(.resolved(Self.resolved(card, outcome)))
    }

    /// 日志追加一条;超上限翻掉最旧的(客户端要的那段翻出去了,服务让流收尾、它重开拿整份)
    private func record(_ kind: RemoteApprovalEvent.Kind) {
        log.append(RemoteApprovalEvent(sequence: nextSequence, kind: kind))
        nextSequence += 1
        if log.count > logLimit { log.removeFirst(log.count - logLimit) }
        onChange?()
    }

    // MARK: - 折算

    /// 放行说明 → 问的话(第一行)与命令块(第二行起;没有就是空)
    static func split(_ reason: String) -> (question: String, command: String) {
        guard let newline = reason.firstIndex(of: "\n") else { return (reason, "") }
        return (String(reason[..<newline]), String(reason[reason.index(after: newline)...]))
    }

    /// 一张挂出的卡 → 契约的 ApprovalRequest
    private static func request(
        _ card: TaskCardApprover.Pending,
        taskCard: @MainActor (String) -> (instruction: String, kind: String?)?
    ) -> Vela_Remote_V1_ApprovalRequest {
        let lines = split(card.reason)
        let info = taskCard(card.taskID)
        return .with {
            $0.requestID = card.requestID
            $0.taskID = card.taskID
            $0.taskInstruction = info?.instruction ?? "读不出"
            $0.taskKind = info?.kind ?? ""
            $0.question = lines.question
            $0.command = lines.command
            // 缺省 = 不出那个按钮
            if let scope = card.alwaysScope { $0.alwaysScope = GateScopeText.alwaysLine(scope) }
            if !card.conversationScope.isEmpty {
                $0.conversationScope = GateScopeText.conversationLine(card.conversationScope)
            }
            $0.onceNotOffered = !card.offersOnce
            $0.onceAlsoRemembers = card.onceAlsoRemembers
            $0.createdAtMs = milliseconds(card.createdAt)
            $0.deadlineMs = milliseconds(card.deadline)
        }
    }

    /// 一张收场的卡 → 契约的 ApprovalResolved
    private static func resolved(_ card: TaskCardApprover.Pending, _ outcome: TaskCardApprover.Outcome) -> Vela_Remote_V1_ApprovalResolved {
        .with {
            $0.requestID = card.requestID
            $0.taskID = card.taskID
            $0.outcome = protoOutcome(outcome)
            $0.decision = protoDecision(outcome, offersOnce: card.offersOnce)
            $0.text = text(of: outcome, offersOnce: card.offersOnce)
        }
    }

    /// 结局 → 契约的 outcome:经 Answer 答的(哪台手机都算)= ANSWERED,Mac 上答的 = ANSWERED_ON_MAC
    private static func protoOutcome(_ outcome: TaskCardApprover.Outcome) -> Vela_Remote_V1_ApprovalOutcome {
        switch outcome {
        case .answered(_, .phone): .answered
        case .answered(_, .mac): .answeredOnMac
        case .timedOut: .timedOut
        case .runStopped: .runStopped
        case .withdrawn, .covered: .withdrawn
        }
    }

    /// 结局 → 答的是哪一个;超时、运行被停与撤下没有答案(UNSPECIFIED,客户端照拒绝画)
    private static func protoDecision(_ outcome: TaskCardApprover.Outcome, offersOnce: Bool) -> Vela_Remote_V1_ApprovalDecision {
        switch outcome {
        case .answered(let decision, _):
            switch decision {
            case .denied: .deny
            // 只问一次的卡收到「放行」(旧手机)按「本次一直同意」算
            case .allowed: offersOnce ? .allow : .allowConversation
            case .session: .allowConversation
            case .always: .always
            case .withdrawn, .expired, .recheck: .unspecified
            }
        case .timedOut, .runStopped, .withdrawn, .covered: .unspecified
        }
    }

    /// 结局的一句话(手机卡上直接显示):哪边答的都写清,超时与运行被停写明按拒绝
    static func text(of outcome: TaskCardApprover.Outcome, offersOnce: Bool = true) -> String {
        // 只问前台的卡:放行就是这场对话里同意
        if !offersOnce, case .answered(.allowed, _) = outcome { return "已同意这场对话里用前台" }
        return switch outcome {
        case .answered(.denied, .mac): "已在 Mac 上拒绝"
        case .answered(.allowed, .mac): "已在 Mac 上放行"
        case .answered(.session, .mac): "已在 Mac 上同意,这场对话里不再问"
        case .answered(.always, .mac): "已在 Mac 上始终允许"
        case .answered(.denied, .phone): "已在手机上拒绝"
        case .answered(.allowed, .phone): "已在手机上放行"
        case .answered(.session, .phone): "已在手机上同意,这场对话里不再问"
        case .answered(.always, .phone): "已在手机上始终允许"
        case .timedOut, .answered(.expired, _): "超时按拒绝"
        case .runStopped: "任务被停止,按拒绝"
        case .covered, .answered(.recheck, _): "同一类已经同意,不用再答"
        case .withdrawn, .answered(.withdrawn, _): "你说了新的话,已撤下,没有执行"
        }
    }

    /// 时刻 → 毫秒(契约的时间字段统一毫秒)
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    // MARK: - 组装根的装配

    /// 接线(ADR-0036 第 3.1 节):数据源适配 + 放行服务,`services` 每次起服务端时算一遍、
    /// 返回同一个服务实例——每个监听地址各起一个服务端,注册的是同一份(流注册表全机一份)。
    /// 单独成函数,接线测试从这里核对(AppEnvironment 在单测里建不起来,测试直接调它)
    @MainActor
    static func wired(approvals: TaskCardApprover, ledger: TaskLedger)
        -> (source: PhoneApprovalSource, service: RemoteApprovalService,
            services: @Sendable () -> [any RegistrableRPCService]) {
        let source = PhoneApprovalSource(approvals: approvals, taskCard: { [ledger] taskID in
            ledger.card(taskID: taskID).map { ($0.instruction, $0.kind) }
        })
        let service = RemoteApprovalService(source: source)
        return (source, service, { [service] in [service] })
    }
}
