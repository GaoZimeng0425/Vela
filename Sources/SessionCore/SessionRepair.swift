import Foundation

// 补收尾:对应 DSH core/session/src/repair.ts。
// 崩溃留下的开放轮、失败步骤的未答调用与分叉种子共用的补齐逻辑。尾部修复不动已关闭的步与轮,
// 只补缺失的工具错误结果与生命周期边界;错误码跨两种原因共用——都陈述同一个事实:
// 这次调用的记录生命周期停在哪。
// 合成事件的序号接着日志排,时间戳沿用最后一个真实事件——保持确定性,也不发明「未来」的时间。

/// 没被记录为已开始的助手工具请求的恢复码。
public let TOOL_NOT_STARTED = "TOOL_NOT_STARTED"

/// 已记录开始、但完成结果没被持久记录的工具调用的恢复码。
public let TOOL_OUTCOME_UNKNOWN = "TOOL_OUTCOME_UNKNOWN"

/// 开放尾轮为什么用合成事件关上:`interrupted` 是对持久日志的崩溃恢复;`forked` 是分叉种子
/// 在源会话的开放轮内切断。原因决定合成 turn/end 的收尾原因、合成错误结果给模型的措辞,
/// 与确定的合成消息 id 前缀(repair.ts:20-29)。
public enum OpenTurnCloseCause: String, Sendable, Equatable {
    case interrupted
    case forked
}

/// 合成错误结果给模型的措辞,按原因区分(repair.ts:31-41)。
enum CloserText {
    static func started(_ cause: OpenTurnCloseCause) -> String {
        switch cause {
        case .interrupted:
            return "The tool call was interrupted after it was recorded, but no result was durably recorded. Its outcome is unknown. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."
        case .forked:
            return "The history inherited by this branch records this tool call starting but does not include its result. The parent session may have completed it after the fork point. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."
        }
    }

    static func notStarted(_ cause: OpenTurnCloseCause) -> String {
        switch cause {
        case .interrupted:
            return "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed."
        case .forked:
            return "The history inherited by this branch has no record of this tool call starting. The parent session may have executed it after the fork point. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."
        }
    }
}

/// 从一段会话的已提交事件里跟踪没答的助手工具请求(repair.ts:100-198)。
/// 从自有步的开头或回放前缀开始 observe,在该步关闭前 results();
/// 状态只保留待定身份,不留事件历史。Swift 里做成结构体,调用方线性使用。
public struct ToolCallRecovery: Sendable {
    private struct PendingCall {
        var turn: Int
        var step: Int
        var callSeq: SessionSeq?
    }

    private var pendingCalls: [(callId: ToolCallId, entry: PendingCall)] = []
    private var last: (seq: SessionSeq, time: Int64)?
    private let cause: OpenTurnCloseCause

    /// `cause` 缺省是活轮/崩溃恢复的 interrupted;分叉种子构造给 forked(repair.ts:109-110)。
    public init(cause: OpenTurnCloseCause = .interrupted) {
        self.cause = cause
    }

    /// 消费下一条已提交事件;关闭的步与轮边界丢弃待定请求(repair.ts:112-149)。
    public mutating func observe(_ event: SessionEvent) {
        last = (event.seq, event.time)
        switch event.data {
        case .turnStart, .turnEnd, .stepEnd:
            pendingCalls.removeAll()
        case .assistantMessage(let data):
            for block in data.message.content {
                if case .toolCall(let call) = block {
                    // 与 JS Map.set 同语义:同 id 已在名单里就原位替换,插入顺序不变。
                    if let index = pendingCalls.firstIndex(where: { $0.callId == call.id }) {
                        pendingCalls[index].entry = PendingCall(turn: data.turn, step: data.step, callSeq: nil)
                    } else {
                        pendingCalls.append((call.id, PendingCall(turn: data.turn, step: data.step, callSeq: nil)))
                    }
                }
            }
        case .toolCall(let data):
            if let index = pendingCalls.firstIndex(where: { $0.callId == data.callId }) {
                pendingCalls[index].entry.callSeq = event.seq
            }
        case .toolResult(let data):
            let callId = data.message.source.callId
            if let index = pendingCalls.firstIndex(where: { $0.callId == callId }) {
                let entry = pendingCalls[index].entry
                if event.surfaceOp == .append && entry.turn == data.turn && entry.step == data.step {
                    pendingCalls.remove(at: index)
                }
            }
        default:
            // 词表是开放的;无关事件保留待定请求(repair.ts:145-147)。
            break
        }
    }

    /// 按助手消息的顺序保守地造错误结果,不改跟踪状态(repair.ts:151-197)。
    /// 序号接在最后观察到的事件之后,时间戳沿用它的 time;调用方先提交这些结果、再 observe
    /// 那些提交,然后才能再 recover。合成消息 id 带 cause 前缀与序号,确定性可断言。
    public func results() -> [SessionEvent] {
        guard let last else { return [] }
        var seq = last.seq.value + 1
        let time = last.time
        var results: [SessionEvent] = []
        // 调用要在它的步之前关上:提供方拒绝悬空的助手调用;插入顺序保持对话顺序。
        for (callId, entry) in pendingCalls {
            let started = entry.callSeq != nil
            let message = ToolResultMessage(
                id: "\(cause.rawValue)-tool-result-\(callId)-\(seq)",
                content: [ContentBlock.text(TextBlock(text: started ? CloserText.started(cause) : CloserText.notStarted(cause)))],
                source: ToolMessageSource(callId: callId),
                toolCallId: callId,
                isError: true,
            )
            results.append(SessionEvent(
                seq: SessionSeq(unvalidated: seq),
                time: time,
                data: .toolResult(ToolResultData(
                    turn: entry.turn,
                    step: entry.step,
                    message: message,
                    error: ToolResultError(
                        name: started ? "ToolOutcomeUnknownError" : "ToolNotStartedError",
                        code: started ? TOOL_OUTCOME_UNKNOWN : TOOL_NOT_STARTED,
                    ),
                )),
                surfaceOp: .append,
                sourceEventSeqs: entry.callSeq.map { [$0] },
            ))
            seq += 1
        }
        return results
    }
}

/// 给开放尾轮合成收尾事件(repair.ts:43-98):没答的调用先补错误结果,再补开放步的
/// step/end 与按原因的 turn/end;平衡或空日志返回空数组。开放轮意味着 events 非空
/// (它的 turn/start 已在日志里),所以 last 必在。
/// - Parameters:
///   - events: 要扫的持久日志(合法的已提交前缀,可能带崩溃尾巴)。
///   - cause: 归属的关闭操作,决定措辞与收尾原因。
public func openTurnClosers(_ events: [SessionEvent], cause: OpenTurnCloseCause) -> [SessionEvent] {
    var openTurn: Int?
    var openStep: Int?
    var recovery = ToolCallRecovery(cause: cause)
    for event in events {
        recovery.observe(event)
        switch event.data {
        case .turnStart(let data):
            openTurn = data.turn
            openStep = nil
        case .turnEnd:
            openTurn = nil
            openStep = nil
        case .stepStart(let data):
            openStep = data.step
        case .stepEnd:
            openStep = nil
        default:
            // 其他事件类型不动轮/步边界游标。
            break
        }
    }
    guard let openTurn, let last = events.last else { return [] }
    var closers = recovery.results()
    var seq = last.seq.value + closers.count + 1
    let time = last.time
    // 先关步,再关轮。
    if let openStep {
        closers.append(SessionEvent(
            seq: SessionSeq(unvalidated: seq),
            time: time,
            data: .stepEnd(StepEndData(turn: openTurn, step: openStep)),
        ))
        seq += 1
    }
    let reason: TurnEndReason = cause == .interrupted ? .interrupted : .forked
    closers.append(SessionEvent(
        seq: SessionSeq(unvalidated: seq),
        time: time,
        data: .turnEnd(TurnEndData(turn: openTurn, reason: reason)),
    ))
    return closers
}

/// 崩溃恢复入口:给尾部轮被中断的持久日志合成 `interrupted` 收尾(repair.ts:200-211)。
/// 分叉种子的 `forked` 收尾走 buildForkSeed。调用方拿到的事件经普通 append 写回,时间戳沿用。
public func interruptedTurnClosers(_ events: [SessionEvent]) -> [SessionEvent] {
    openTurnClosers(events, cause: .interrupted)
}
