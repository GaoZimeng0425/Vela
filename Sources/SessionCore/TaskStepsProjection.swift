import Foundation

// 任务卡的步骤投影:Vela 自有,DSH 没有对应物。切换前任务卡上的一步由干活 Agent 运行器在工具
// 跑完时发一条进度事件带来(WorkerAgentRunner 的 oneLine);切换后运行器不再另记,任务卡实时
// 步进、归档对账、点开某一步看用量都从这个投影读(ADR-0033 第 11.6 节)。
//
// 键名 "task-steps",stateVersion 1。带视图,进投影缓存与摘要键集合。

/// 任务卡上的一步:一次执行过的工具调用。
public struct TaskStepRow: Sendable, Equatable, Codable {
    /// 这一步的调用 id(按它在日志里找工具结果全文)。
    public var callId: ToolCallId
    public var tool: String
    /// 一句话结果。
    public var note: String
    public var failed: Bool
    /// 这一步 `tool/result` 的序号与时刻(Unix 毫秒)。
    public var seq: Int
    public var at: Int64
    /// 从 `tool/call` 到结果之间隔的毫秒数;记不到那次调用时为 nil。
    public var durationMilliseconds: Int64?
    /// 发出这次调用的那条回复的用量(ADR-0026 第 3 节);那条回复没报用量时为 nil。
    public var usage: TokenUsage?

    public init(callId: ToolCallId, tool: String, note: String, failed: Bool, seq: Int, at: Int64,
                durationMilliseconds: Int64? = nil, usage: TokenUsage? = nil) {
        self.callId = callId
        self.tool = tool
        self.note = note
        self.failed = failed
        self.seq = seq
        self.at = at
        self.durationMilliseconds = durationMilliseconds
        self.usage = usage
    }
}

public struct TaskStepsState: Sendable, Equatable, Codable {
    public var steps: [TaskStepRow] = []

    /// 已发出 `tool/call`、还没等到 `tool/result` 的调用:工具名、发出的时刻、发出它的那条回复的用量。
    struct OpenCall: Sendable, Equatable, Codable {
        var tool: String
        var calledAt: Int64
        var usage: TokenUsage?
    }

    /// 最近一条回复里每个调用的用量,按调用 id;调用执行时取走。下一条回复到来时整份换掉:
    /// 上一条回复的调用到那时都已结算,这份表不会越积越大。
    var replyUsage: [ToolCallId: TokenUsage] = [:]
    var openCalls: [ToolCallId: OpenCall] = [:]

    public init() {}
}

/// `task-steps` 投影:每执行过的一次工具调用折成一行。
public struct TaskStepsProjection: SessionProjectionWiring {
    public static let key = "task-steps"
    public static let stateVersion = 1
    public typealias State = TaskStepsState
    public typealias View = [TaskStepRow]

    public init() {}

    public static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> TaskStepsState {
        TaskStepsState()
    }

    /// 折算:`assistant/message` 记下它带出的每个调用的用量;`tool/call` 记下开工;`tool/result`
    /// 收成一行(工具名、一句话结果、调用 id、时刻、耗时、那一步的用量)。`tool/result` 事后被
    /// 改写内容时(surface replace,只许改内容)更新那一行,不另起一行。别的事件原样返回传入的状态。
    public func apply(_ state: TaskStepsState, event: SessionEvent) throws -> TaskStepsState {
        switch event.data {
        case .assistantMessage(let data):
            var next = state
            next.replyUsage = [:]
            for block in data.message.content {
                if case .toolCall(let call) = block {
                    next.replyUsage[call.id] = data.usage
                }
            }
            return next
        case .toolCall(let data):
            var next = state
            next.openCalls[data.callId] = TaskStepsState.OpenCall(tool: data.name, calledAt: event.time,
                                                                  usage: state.replyUsage[data.callId])
            return next
        case .toolResult(let data):
            var next = state
            let callId = data.message.toolCallId
            let open = next.openCalls.removeValue(forKey: callId)
            let note = Self.note(of: data.message)
            let failed = data.message.isError == true
            // 调用已结算后又来一条同 id 的结果:是内容改写,只改那一行的话与时刻,工具名、耗时、
            // 用量照旧。
            if open == nil, let index = next.steps.lastIndex(where: { $0.callId == callId }) {
                next.steps[index].note = note
                next.steps[index].failed = failed
                next.steps[index].seq = event.seq.value
                next.steps[index].at = event.time
                return next
            }
            next.steps.append(TaskStepRow(callId: callId,
                                          tool: open?.tool ?? "",
                                          note: note,
                                          failed: failed,
                                          seq: event.seq.value,
                                          at: event.time,
                                          durationMilliseconds: open.map { event.time - $0.calledAt },
                                          usage: open?.usage))
            return next
        default:
            return state
        }
    }

    public func view(_ state: TaskStepsState) -> [TaskStepRow] {
        state.steps
    }

    /// 一句话结果,与切换前 `WorkerAgentRunner.oneLine` 同一条规矩:结果全文的第一行,超过
    /// 80 个字符截断加省略号;失败的前面加「失败:」。
    static func note(of message: ToolResultMessage) -> String {
        var detail = ""
        for block in message.content {
            if case .text(let text) = block {
                detail = text.text
                break
            }
        }
        let first = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let line = first.count > 80 ? String(first.prefix(80)) + "…" : first
        return message.isError == true ? "失败:\(line)" : line
    }
}
