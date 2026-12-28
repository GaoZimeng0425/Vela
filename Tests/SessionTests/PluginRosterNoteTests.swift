import Foundation
import SessionCore
import Synchronization
import Testing
import TestWaits
@testable import AgentCore
@testable import Session

/// 插件清单进对话的时机(ADR-0045 第 5 条):真的 AgentLoop 与会话记录,假模型
@MainActor
@Suite("插件清单·什么时候给", .timeLimit(.minutes(1)))
struct PluginRosterNoteTests {
    typealias AssistantMessage = AgentCore.AssistantMessage

    private final class Current: Sendable {
        private let note: Mutex<PluginRosterNote?>
        init(_ text: String?) { note = Mutex(text.map { PluginRosterNote(text: $0) }) }
        var value: PluginRosterNote? {
            get { note.withLock { $0 } }
            set { note.withLock { $0 = newValue } }
        }
    }

    /// 执行时改一下清单:跑着的时候开关变了
    private struct Flipping: ToolExecuting {
        let flip: @Sendable () -> Void
        var specs: [ToolSpec] { LedgerQuickTools().specs }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            flip()
            return .success("做完了")
        }
    }

    private nonisolated static let v1 = "〔插件清单〕\n- slack:开着。介绍:甲乙丙丁"
    private nonisolated static let v2 = "〔插件清单〕\n- slack:没开。介绍:甲乙丙丁"
    private static let none = PluginRosterNote(text: "〔插件清单〕\n现在没有插件", isEmpty: true)
    private static let ok = AssistantMessage(text: "好")

    private func wire(_ runner: MainAgentRunner, _ current: Current) {
        runner.pluginRoster = { current.value }
        runner.stepNotes = { [] }
    }

    private func rosters(_ request: ModelRequest) -> [String] {
        request.items.compactMap { item in
            if case .user(let text) = item, text.hasPrefix(ChatProjection.pluginRosterPrefix) { text } else { nil }
        }
    }

    @Test("头一次排在用户那句话后面;没变不加")
    func firstThenUnchanged() async {
        let model = LedgerScriptedModel([Self.ok])
        let runner = makeMainRunner(model)
        wire(runner, Current(Self.v1))
        await runner.run(typed: "一")
        #expect(model.requests[0].items.count == 2 && model.requests[0].items[1] == .user(Self.v1))
        await runner.run(typed: "二")
        #expect(rosters(model.requests[1]) == [Self.v1])
    }

    @Test("正在跑时变了下一步就看到;系统提示词、工具清单、之前的历史逐字不变")
    func changedWhileRunning() async {
        let call = AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "shell", args: [:])])
        let model = LedgerScriptedModel([call, Self.ok])
        let current = Current(Self.v1)
        let runner = MainAgentRunner(model: model, tools: Flipping { current.value = PluginRosterNote(text: Self.v2) },
                                     status: LedgerSilentPanel(), sessions: AgentSessions(), modelName: "glm", feed: ChatFeed())
        wire(runner, current)
        await runner.run(typed: "一")
        #expect(model.requests.count == 2)
        let (before, after) = (model.requests[0], model.requests[1])
        #expect(rosters(after) == [Self.v1, Self.v2] && after.items.last == .user(Self.v2))
        #expect(after.system == before.system && after.tools == before.tools)
        #expect(Array(after.items.prefix(before.items.count)) == before.items)
    }

    @Test("空着时变了不开一轮;下一句一起给;变了又变回来一条不加")
    func changedWhileIdle() async {
        let model = LedgerScriptedModel([Self.ok])
        let current = Current(Self.v1)
        let runner = makeMainRunner(model)
        wire(runner, current)
        await runner.run(typed: "一")
        current.value = PluginRosterNote(text: Self.v2)
        current.value = PluginRosterNote(text: Self.v1)
        await runner.run(typed: "二")
        #expect(rosters(model.requests[1]) == [Self.v1])
        current.value = PluginRosterNote(text: Self.v2)
        #expect(model.requests.count == 2 && !runner.isRunning)
        await runner.run(typed: "三")
        #expect(rosters(model.requests[2]) == [Self.v1, Self.v2])
    }

    @Test("重启后接回同一场对话:认出上次那份,一样就不加")
    func recognisedAfterRestart() async throws {
        let (sessions, root) = try tempSessions("roster-restart")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = makeMainRunner(LedgerScriptedModel([Self.ok]), sessions: sessions)
        wire(first, Current(Self.v1))
        await first.run(typed: "一")
        await first.flush()
        await abandonProcess(first, sessions: sessions)
        let model = LedgerScriptedModel([Self.ok])
        let reborn = makeMainRunner(model, sessions: try AgentSessions(root: root) { _ in })
        wire(reborn, Current(Self.v1))
        await reborn.recover()
        await reborn.run(typed: "二")
        #expect(rosters(model.requests[0]) == [Self.v1])
        #expect(reborn.session?.id == first.session?.id)
    }

    @Test("干活 Agent 接着做同一件任务:上次那份还在,不重复给")
    func workerResumed() async throws {
        let (sessions, root) = try tempSessions("roster-worker")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LedgerScriptedModel([Self.ok])
        let profile = AgentProfile(id: "w", summary: "w", systemPrompt: "干活", usesScreen: false)
        let worker = WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: model,
                                       tools: LedgerQuickTools(), sensors: LedgerQuietSensor(), approvals: TaskCardApprover(),
                                       permissions: PermissionState(), frontmostBundleID: { nil }, landing: { $0 },
                                       sessions: sessions)
        worker.pluginRoster = { PluginRosterNote(text: Self.v1) }
        let first = WorkerTask(taskID: "t", kind: "w", instruction: "做事", triggerSeq: 1, rootSeq: 1)
        let done = try #require(await TestWaits.value(Task { await worker.run(first) { _ in } }))
        let again = WorkerTask(taskID: "t", kind: "w", instruction: "做事", triggerSeq: 2, rootSeq: 1, round: 2,
                               resumes: try #require(done.journalID))
        let message = userMessage(id: "more", text: "接着做")
        let resumed = try #require(await TestWaits.value(Task { await worker.run(again, notices: [message]) { _ in } }))
        #expect(resumed.journalID == done.journalID && model.requests.count == 2)
        #expect(rosters(try #require(model.requests.last)) == [Self.v1])
    }

    @Test("上次那份被压缩盖掉了:下一步再给一份完整的")
    func givenAgainAfterCompaction() async throws {
        let draft = CheckpointTemplate.sections.enumerated().map { "## \($0.offset + 1). \($0.element)\n无" }
            .joined(separator: "\n")
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 12_000)),
                                           model: LedgerScriptedModel([AssistantMessage(text: draft)]), modelName: "cheap")
        let model = LedgerScriptedModel([Self.ok])
        let runner = makeMainRunner(model, compactor: compaction)
        wire(runner, Current(Self.v1))
        let long = String(repeating: "话", count: 1_200)
        await runner.run(typed: "第一句" + long)
        await runner.run(typed: "第二句" + long)
        #expect(await runner.compact() == .done)
        await runner.run(typed: "第三句")
        #expect(rosters(try #require(model.requests.last)) == [Self.v1])
        #expect(try #require(runner.session).userTexts.filter { $0 == Self.v1 }.count == 2)
    }

    @Test("一个都没有、也没出现过:请求和没接插件时一样;出现过又没了:说一次")
    func nothingInstalled() async {
        let plain = LedgerScriptedModel([Self.ok])
        await makeMainRunner(plain).run(typed: "一")
        let model = LedgerScriptedModel([Self.ok])
        let current = Current(nil)
        current.value = Self.none
        let runner = makeMainRunner(model)
        wire(runner, current)
        await runner.run(typed: "一")
        #expect(model.requests[0].items == plain.requests[0].items && model.requests[0].system == plain.requests[0].system)
        current.value = PluginRosterNote(text: Self.v1)
        await runner.run(typed: "二")
        current.value = Self.none
        await runner.run(typed: "三")
        await runner.run(typed: "四")
        #expect(rosters(model.requests[3]) == [Self.v1, Self.none.text])
    }

    @Test("还不知道有哪些(没扫完):什么也不说")
    func unknownYet() async {
        let model = LedgerScriptedModel([Self.ok])
        let runner = makeMainRunner(model)
        wire(runner, Current(nil))
        await runner.run(typed: "一")
        #expect(model.requests[0].items.count == 1)
    }

    @Test("用户自己打的、别的挂钩加的同样开头不算")
    func onlyOwnEntries() async throws {
        let session = try await makeStoredSession(AgentSessions(), id: sessionID(Date()), kind: AgentSessions.dialogueKind)
        for (id, source) in [("u", MessageSource.user), ("h", SessionRequestAssembly.userSource(hook: "别的"))] {
            try session.append(.userMessage(UserMessage(id: id, content: [.text(TextBlock(text: Self.v1))], source: source)),
                               surfaceOp: .append)
        }
        #expect(PluginRosterNote(text: Self.v1).addition(to: session) == Self.v1)
    }

    @Test("对话窗口不出行、翻记录搜不到")
    func hiddenFromPeople() async throws {
        let runner = makeMainRunner(LedgerScriptedModel([Self.ok]))
        wire(runner, Current(Self.v1))
        await runner.run(typed: "一")
        let events = try #require(runner.session).snapshotEvents()
        let rows = try #require(AgentSessions.chatView(folding: events)).rows
        #expect(!rows.isEmpty && !rows.contains { "\($0)".contains("甲乙丙丁") })
        let hits = AgentSessions.hits(in: events, book: 0, matching: "甲乙丙丁", range: DateInterval(start: .distantPast, end: .distantFuture),
                                      skippingTools: [])
        #expect(hits.isEmpty)
    }

    @Test("干活 Agent:排在任务说明后面,跑着的时候变了下一步看到")
    func worker() async {
        let call = AssistantMessage(text: "", calls: [ToolCall(id: "c", name: "shell", args: [:])])
        let model = LedgerScriptedModel([call, Self.ok])
        let current = Current(Self.v1)
        let profile = AgentProfile(id: "w", summary: "w", systemPrompt: "干活", usesScreen: false)
        let worker = WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: model,
                                       tools: Flipping { current.value = PluginRosterNote(text: Self.v2) },
                                       sensors: LedgerQuietSensor(), approvals: TaskCardApprover(),
                                       permissions: PermissionState(mode: .autoApprove),
                                       frontmostBundleID: { nil }, landing: { $0 })
        worker.pluginRoster = { current.value }
        let task = WorkerTask(taskID: "t", kind: "w", instruction: "做事", triggerSeq: 1, rootSeq: 1)
        _ = await TestWaits.value(Task { await worker.run(task) { _ in } })
        // 再往后是这一步现看的屏幕
        #expect(model.requests[0].items.count == 3 && model.requests[0].items[1] == .user(Self.v1))
        #expect(rosters(model.requests[1]) == [Self.v1, Self.v2])
    }
}
