import ACPClient
import AgentCore
import Foundation
import SessionCore

/// 外部 agent 的一轮:起进程、说任务、把它的进展记进会话、替用户答放行、收结论
@MainActor
final class ExternalAgentRun {
    /// 会话记录里这些回复的提供方:用的是它自己的账号,不算进 Vela 的用量
    nonisolated static let provider = "acp"
    /// 停下之后给它多久自己收尾
    private nonisolated static let stopGrace = Duration.seconds(5)

    /// 它那边的会话号与目录;会话号在建好之前为空
    private struct Remote: Codable {
        var session: String?
        var folder: String
    }

    /// 还没做完的一次工具调用
    private struct Step {
        var call: ACPToolCall
        /// 它之前说的那段话
        let lead: String
        var isAnnounced = false
    }

    private let task: WorkerTask
    private let agent: String
    private let session: SessionLog
    private let sessions: AgentSessions
    private let approvals: TaskCardApprover
    private let permissions: PermissionState
    private let progress: @MainActor (WorkerTaskProgress) -> Void
    private let report: WorkerStepReport
    private let turn: Int
    private var step = 0

    private var folder = ""
    private var connection: ACPConnection?
    private var canSteer = false
    private var open: [String: Step] = [:]
    /// 已经记完的:之后再来的更新不理
    private var done: Set<String> = []
    /// 最后一次工具调用之后说的话:一轮结束时就是结论
    private var text = ""
    /// 放行没通过的原因:有了就停下这一轮
    private var denial: String?

    private(set) var noticesRead = 0
    /// 等它这一轮做完再说的捎话
    private(set) var queue: [UserMessage] = []
    /// 它说插进去了、还没看到后续动静的
    private var injected: [UserMessage] = []
    private var steering: Task<Void, Never>?
    /// 接回时有的 agent 会把旧对话重放一遍:会话备好之前的都不是这一轮的
    private var isListening = false
    private var isPrompting = false
    private var isClosed = false

    init(task: WorkerTask, agent: String, session: SessionLog, sessions: AgentSessions, approvals: TaskCardApprover,
         permissions: PermissionState, progress: @escaping @MainActor (WorkerTaskProgress) -> Void) {
        self.task = task
        self.agent = agent
        self.session = session
        self.sessions = sessions
        self.approvals = approvals
        self.permissions = permissions
        self.progress = progress
        report = WorkerStepReport(redact: sessions.redacted)
        turn = AgentLoop.nextTurn(in: session)
    }

    // MARK: - 一轮

    func drive(notices: [UserMessage], launch: (URL) async throws -> (launch: ACPLaunch, version: String)) async -> WorkerTaskResult.Outcome {
        put(.turnStart(TurnStartData(turn: turn)))
        var outcome: WorkerTaskResult.Outcome
        do {
            outcome = try await converse(notices: notices, launch: launch)
        } catch {
            outcome = .failed(.error, detail: sessions.redacted(Self.detail(of: error, agent: agent)))
        }
        isClosed = true
        await connection?.stop()
        // 先看停止:停下时它可能报错、也可能进程先没了
        let timedOut = approvals.takeTimedOut(taskID: task.taskID)
        if Task.isCancelled {
            outcome = .failed(.stopped, detail: nil)
        } else if let denial {
            outcome = .failed(.approvalDenied, detail: timedOut ? "等 \(approvals.timeoutDescription)无人处理,按拒绝收尾:\(denial)" : denial)
        }
        for id in open.keys.sorted() { close(id, ended: true) }
        flushText()
        put(.turnEnd(TurnEndData(turn: turn, reason: Self.endReason(of: outcome))))
        return outcome
    }

    private func converse(notices: [UserMessage], launch: (URL) async throws -> (launch: ACPLaunch, version: String)) async throws -> WorkerTaskResult.Outcome {
        // 排着队、接着做、Webhook 直通来的都从这里过
        guard permissions.mode != .readOnly else { throw ACPError("现在是只读规划档,\(agent) 会改文件,先不让它干;换一档再派") }
        let previous = remote()
        guard let place = (previous?.folder ?? task.folder).flatMap(ExternalAgentRunner.folder) else {
            throw ACPError("不知道在哪个目录里干,或目录不在了:派给 \(agent) 的活要带 folder(绝对路径)")
        }
        folder = place.path
        remember(session: previous?.session)
        let (launch, version) = try await launch(place)
        try Task.checkCancellation()
        let connection = try ACPConnection(launch, handlers: .init(
            update: { [weak self] in await self?.take($0) }, permission: { [weak self] in await self?.answer($0) }))
        self.connection = connection
        return try await withTaskCancellationHandler {
            let capabilities = try await connection.initialize(version: version)
            if let old = previous?.session {
                try await connection.reopen(old, in: place, capabilities: capabilities)
            } else {
                remember(session: try await connection.newSession(in: place))
            }
            canSteer = capabilities.steers
            isListening = true
            try Task.checkCancellation()
            return try await talk(connection, opening: opening(notices, isNew: previous?.session == nil))
        } onCancel: {
            connection.interrupt(grace: Self.stopGrace)
        }
    }

    /// 说一句、等它做完;这当口攒下的捎话接着说
    private func talk(_ connection: ACPConnection, opening: [UserMessage]) async throws -> WorkerTaskResult.Outcome {
        queue = opening + queue
        while true {
            let batch = queue
            queue = []
            flushText()
            batch.forEach(admit)
            isPrompting = true
            defer { isPrompting = false }
            let reason = try await connection.prompt(batch.map { SessionRequestAssembly.text(of: $0.content) }.joined(separator: "\n\n"))
            isPrompting = false
            await steering?.value
            // 说插进去了、却一点动静都没有就收了尾的:它可能没读到,再说一遍
            queue = injected + queue
            injected = []
            // 看队列与关口之间没有 await:关上之后到的由任务池另开一轮
            guard reason == .endTurn, !queue.isEmpty, denial == nil, !Task.isCancelled else {
                isClosed = true
                return ending(reason)
            }
        }
    }

    private func ending(_ reason: ACPStopReason) -> WorkerTaskResult.Outcome {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch reason {
        case .endTurn: return .completed(conclusion: said.isEmpty ? "完成" : said)
        case .maxTokens: return .failed(.truncated, detail: said.isEmpty ? nil : said)
        case .maxTurnRequests: return .failed(.stepsExhausted, detail: said.isEmpty ? "\(agent) 走到了它自己的步数上限" : said)
        case .refusal: return .failed(.error, detail: "\(agent) 拒绝做这件事" + (said.isEmpty ? "" : ":\(said)"))
        case .cancelled: return .failed(.error, detail: "\(agent) 自己中断了这一轮")
        case .unknown(let reason): return .failed(.error, detail: "\(agent) 没做完就停了(\(reason))")
        }
    }

    /// 第一句:新开的说任务本身,接着做的说捎来的话
    private func opening(_ notices: [UserMessage], isNew: Bool) -> [UserMessage] {
        guard isNew else { return notices }
        let brief = UserMessage(id: UUID().uuidString, content: [.text(TextBlock(text: WorkerAgentRunner.render(task)))], source: .user)
        return [brief] + notices
    }

    // MARK: - 捎话

    /// 能插就插进正在跑的这一轮,插不进就等它做完再说;已经收尾返回 false
    func steer(_ message: UserMessage) -> Bool {
        guard !isClosed, denial == nil else { return false }
        guard isPrompting, canSteer, let connection else {
            queue.append(message)
            return true
        }
        let earlier = steering
        steering = Task {
            await earlier?.value
            // 没回音的也重说一遍:宁可说两遍,不丢
            let isIn = (try? await connection.steer(SessionRequestAssembly.text(of: message.content)) { [weak self] in
                await self?.landed(message)
            }) ?? false
            if !isIn { queue.append(message) }
        }
        return true
    }

    /// 它说插进去了:连接在读它的下一行之前调这里
    private func landed(_ message: UserMessage) {
        injected.append(message)
    }

    private func admit(_ message: UserMessage) {
        put(.userMessage(message), surface: true)
        if message.id.hasPrefix("event:") { noticesRead += 1 }
    }

    // MARK: - 它的进展

    private func take(_ update: ACPUpdate) async {
        if case .other = update { return }
        guard isListening, !isClosed else { return }
        injected.forEach(admit)
        injected = []
        switch update {
        case .message(let chunk): text += chunk
        case .tool(let call): await take(call)
        case .other: break
        }
    }

    private func take(_ update: ACPToolCall) async {
        guard !done.contains(update.id) else { return }
        let call = merge(update)
        guard call.status == .completed || call.status == .failed else { return }
        close(call.id)
        do {
            try await sessions.checkpointPolicy.atNextRequestBoundary(session)
        } catch {
            DebugLog.write("任务 \(task.taskID) 的这一步没落盘:\(error)")
        }
    }

    /// 并进已知的那条;输入到了就在卡上报开始
    @discardableResult
    private func merge(_ update: ACPToolCall) -> ACPToolCall {
        if open[update.id] == nil {
            open[update.id] = Step(call: update, lead: text)
            text = ""
        }
        let call = open[update.id]?.call.updated(by: update) ?? update
        open[update.id]?.call = call
        if call.hasInput, open[update.id]?.isAnnounced == false {
            open[update.id]?.isAnnounced = true
            progress(report.started(call.recorded(id: callID(call.id))))
        }
        return call
    }

    /// 做完的一次调用记成完整的一步。做完才记:几件可能同时在做,记录里的步要一步接一步
    private func close(_ id: String, ended: Bool = false) {
        guard let last = open.removeValue(forKey: id) else { return }
        done.insert(id)
        let call = last.call.recorded(id: callID(id))
        let result = last.call.recordedResult(ended: ended)
        let arguments = call.arguments.encoded()
        record(text: last.lead, calls: [ToolCallBlock(id: call.id, name: call.name, arguments: arguments)]) { step in
            put(.toolCall(ToolCallData(turn: turn, step: step, callId: call.id, name: call.name, arguments: arguments)))
            put(.toolResult(ToolResultData(turn: turn, step: step, message: createToolResultMessage(
                .init(callId: call.id, content: [.text(TextBlock(text: result.detail))], isError: !result.ok)))), surface: true)
        }
        if !last.isAnnounced { progress(report.started(call)) }
        progress(report.finished(call, result))
    }

    /// 没跟着工具调用的话自成一步
    private func flushText() {
        let said = text
        text = ""
        if !said.isEmpty { record(text: said, calls: []) { _ in } }
    }

    private func record(text: String, calls: [ToolCallBlock], then finish: (Int) -> Void) {
        step += 1
        put(.stepStart(StepStartData(turn: turn, step: step)))
        let content = (text.isEmpty ? [] : [ContentBlock.text(TextBlock(text: text))]) + calls.map(ContentBlock.toolCall)
        put(.assistantMessage(AssistantMessageData(
            turn: turn, step: step,
            message: createAssistantMessage(content: content, provider: Self.provider, model: task.kind), stream: [])), surface: true)
        finish(step)
        put(.stepEnd(StepEndData(turn: turn, step: step)))
    }

    /// 它的编号只在它那一场里不重复
    private func callID(_ id: String) -> String { "\(turn):\(id)" }

    // MARK: - 放行

    private func answer(_ request: ACPPermissionRequest) async -> ACPPermissionRequest.Choice? {
        guard isListening, !isClosed, denial == nil, !Task.isCancelled else { return nil }
        let call = merge(request.tool)
        let recorded = call.recorded(id: callID(call.id))
        let decide = { (outcome: GateDecision.Outcome, reason: String, always: Bool?) in
            GateRecording.append(GateDecision(callID: recorded.id, tool: recorded.name, ruleID: nil, reason: reason,
                                              outcome: outcome, always: always), to: self.session)
        }
        switch ExternalGate(agent: agent, folder: folder, mode: permissions.mode).verdict(on: call) {
        case .allow:
            decide(.autoApproved, "", nil)
            return .allowOnce
        case .refuse(let reason):
            decide(.rejected, reason, nil)
            return .rejectOnce
        case .ask(let reason, let always):
            let scope = always && request.offers(.allowAlways) ? "由 \(agent) 记住,可能包括这个项目里同类的全部操作" : nil
            let approver = approvals.approver(for: task.taskID, onPending: { [progress] in progress(.approvalPending) },
                                              onSettled: { [progress] _ in progress(.approvalSettled) })
            let answer = await approver.approve(ApprovalRequest(reason: reason, alwaysScope: scope))
            // 先看停没停:停下时挂着的卡也按过期返回
            guard !isClosed, denial == nil, !Task.isCancelled else {
                decide(.cancelled, reason, nil)
                return nil
            }
            switch answer {
            case .allowed, .always:
                decide(.approved, reason, answer == .always ? true : nil)
                return answer == .always ? .allowAlways : .allowOnce
            case .denied, .expired, .withdrawn, .recheck:
                decide(.denied, reason, nil)
                denial = reason
                connection?.interrupt(grace: Self.stopGrace)
                return nil
            }
        }
    }

    // MARK: - 记录

    private func put(_ data: SessionEventData, surface: Bool = false) {
        do {
            try session.append(data, surfaceOp: surface ? .append : nil)
        } catch {
            DebugLog.write("任务 \(task.taskID) 的会话没写进:\(error)")
        }
    }

    private func remember(session id: String?) {
        AgentSessions.note(.externalSession, Remote(session: id, folder: folder), in: session)
    }

    private func remote() -> Remote? {
        session.snapshotEvents().reversed().lazy.compactMap { event -> Remote? in
            guard case .plugin(let record) = event.data, record.type == VelaRecordType.externalSession.rawValue,
                  let folder = record.data["folder"]?.stringValue else { return nil }
            return Remote(session: record.data["session"]?.stringValue, folder: folder)
        }.first
    }

    private static func detail(of error: any Error, agent: String) -> String {
        guard let error = error as? ACPError else { return "\(agent) 起不来:\(error.localizedDescription)" }
        return error.needsLogin ? "\(agent) 还没登录:先在终端里打开它登录一次,再派" : "\(agent):\(error.message)"
    }

    private static func endReason(of outcome: WorkerTaskResult.Outcome) -> SessionCore.TurnEndReason {
        switch outcome {
        case .completed: .completed
        case .failed(.stopped, _), .failed(.approvalDenied, _): .aborted(reason: .user)
        case .failed(.truncated, _): .maxTokens
        case .failed(.stepsExhausted, _): .stepLimit
        case .failed(.stuck, _): .stuck
        case .failed(.error, let detail): .error(LlmFailure(message: detail ?? "", code: "UNKNOWN"))
        }
    }
}
