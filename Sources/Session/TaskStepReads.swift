import AgentCore
import Foundation
import SessionCore

// 从会话记录里读任务卡上的步骤:点开一步的全文,与旧任务没有说明的那些步骤补什么(ADR-0024 4.6 第 8 条:步骤明细以会话记录为准)

/// 点开一步看到的全文,依次是:它当时说的那句话、真实命令(别的工具是它的参数)、输出。没有的为 nil,不留空行
public struct TaskStepRecord: Sendable, Equatable {
    public let ok: Bool
    public let said: String?
    public let input: String?
    /// 工具结果全文;还在跑、或没跑完就停了为 nil
    public let output: String?

    public init(ok: Bool = true, said: String? = nil, input: String? = nil, output: String? = nil) {
        self.ok = ok
        self.said = said
        self.input = input
        self.output = output
    }

    /// 没有结果时写在输出那一处的话
    public static let noOutputYet = "(还没有结果)"

    /// 接成一段:三部分之间各空一行
    public var detail: String { [said, input, output ?? Self.noOutputYet].compactMap(\.self).joined(separator: "\n\n") }
}

/// 旧任务的一步补什么:说明,与走完了的那一句结果(按现在的规矩重新认,分得出「未执行」与「无结果」)
public struct TaskStepFill: Sendable, Equatable {
    public let detail: String
    /// 没有结果的为 nil
    public let ok: Bool?
    public let note: String

    public init(detail: String, ok: Bool? = nil, note: String = "") {
        self.detail = detail
        self.ok = ok
        self.note = note
    }
}

extension AgentSessions {
    /// 某一步的全文。按调用 id 对;只取原样追加的那条(瘦身短版是替换进来的,不算)。密钥抹过(在跑的会话,内存里是原文)。
    /// id 不是会话 id 的写法、读不出、没有这个调用时为 nil
    public func taskStepResult(sessionID: String, callID: String) async -> TaskStepRecord? {
        guard let events = try? await events(of: sessionID), let step = Self.stepDetail(in: events, callID: callID) else { return nil }
        return TaskStepRecord(ok: step.ok, said: step.said.map(redacted), input: step.input.map(redacted), output: step.output.map(redacted))
    }

    static func stepDetail(in events: [SessionEvent], callID: String) -> TaskStepRecord? {
        var called: (said: String?, input: String?)?
        var finished: TaskStepRecord?
        // 接着做的几轮记在同一场会话里,有的模型每轮的调用 id 从头编:取最后一次
        for event in events where event.surfaceOp == .append {
            switch event.data {
            case .assistantMessage(let data):
                let reply = SessionRequestAssembly.reply(from: data.message.content)
                guard let call = reply.calls.first(where: { $0.id == callID }) else { continue }
                finished = nil
                let said = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                called = (said.isEmpty ? nil : said, ToolActivity.input(of: call))
            case .toolResult(let data) where data.message.toolCallId == callID:
                finished = TaskStepRecord(ok: data.message.isError != true, said: called?.said, input: called?.input,
                                          output: SessionRequestAssembly.text(of: data.message.content))
            default: continue
            }
        }
        if let finished { return finished }
        // 还在跑、或没跑完就停了:看得到要跑的是什么
        return called.map { TaskStepRecord(said: $0.said, input: $0.input) }
    }

    /// 一件任务里每次调用的说明与结果(调用 id → 补什么),给没有说明的旧步骤用。与新任务报进度同一份取值:
    /// 先抹密钥、再并行、最后截短。只读不写;读不出(文件清掉了、坏了)为空
    public func taskStepFills(sessionID: String) async -> [String: TaskStepFill] {
        guard let events = try? await events(of: sessionID) else { return [:] }
        return Self.stepFills(in: events, redact: redacted)
    }

    static func stepFills(in events: [SessionEvent], redact: @escaping @Sendable (String) -> String) -> [String: TaskStepFill] {
        let rejected = GateRecording.rejectedCalls(in: events)
        let report = WorkerStepReport(redact: redact, isRejected: { rejected.contains($0) })
        var calls: [String: ToolCall] = [:]
        var fills: [String: TaskStepFill] = [:]
        for event in events where event.surfaceOp == .append {
            switch event.data {
            case .assistantMessage(let data):
                for call in SessionRequestAssembly.reply(from: data.message.content).calls {
                    calls[call.id] = call
                    fills[call.id] = TaskStepFill(detail: report.detail(of: call))
                }
            case .toolResult(let data):
                guard let call = calls[data.message.toolCallId] else { continue }
                let outcome = report.outcome(of: call, ToolResult(recorded: data))
                fills[call.id] = TaskStepFill(detail: report.detail(of: call), ok: outcome.ok, note: outcome.note)
            default: continue
            }
        }
        return fills
    }
}

extension ToolResult {
    /// 日志里的一条工具结果:成败在消息上,效果分档在 `meta.effect`;图不带
    init(recorded data: ToolResultData) {
        self.init(ok: data.message.isError != true, detail: SessionRequestAssembly.text(of: data.message.content),
                  effect: data.meta?["effect"]?.stringValue.flatMap(SessionRequestAssembly.effect(named:)), card: ToolCard(recorded: data))
    }
}
