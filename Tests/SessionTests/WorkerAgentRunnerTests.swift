import AgentCore
import Foundation
import SessionCore
import Testing
import TestWaits
@testable import Session

/// 干活 Agent 的一次运行(ADR-0024 4.2;ADR-0033 第 11.3 节):一次运行一场会话,`WorkerTaskResult.journalID`
/// 是会话 id。假模型 / 假工具,断言进度、结果;会话头与收尾、门控裁决都记在这场会话的事件里,经 `sessions.events(of:)` 读回。
@MainActor
@Suite("WorkerAgentRunner", .timeLimit(.minutes(1)))
struct WorkerAgentRunnerTests {
    private let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "打开备忘录新建一条", triggerSeq: 7, rootSeq: 3)

    private func runner(_ model: ControlledModel, tools: FakeWorkerTools = FakeWorkerTools(), profile: AgentProfile = .desktop,
                        approvals: TaskCardApprover = TaskCardApprover(), sessions: AgentSessions = AgentSessions(),
                        permissions: PermissionState = PermissionState(), maxSteps: Int = 30) -> WorkerAgentRunner {
        WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: model, tools: tools, sensors: BlankScreenSensor(), approvals: approvals,
                          permissions: permissions, frontmostBundleID: { nil }, landing: { $0 }, sessions: sessions,
                          modelName: "m", maxSteps: maxSteps)
    }

    /// 进度收集
    final class ProgressLog {
        var all: [WorkerTaskProgress] = []
    }

    /// 会话事件里的某一种 Vela 自有记录的载荷,按先后
    private func records(_ events: [SessionEvent], _ type: VelaRecordType) -> [SessionCore.JSONValue] {
        events.compactMap { event in
            guard case .plugin(let record) = event.data, record.type == type.rawValue else { return nil }
            return record.data
        }
    }

    private func decoded<T: Decodable>(_ value: SessionCore.JSONValue, as type: T.Type = T.self) -> T? {
        try? JSONDecoder().decode(T.self, from: Data(value.encoded().utf8))
    }

    @Test("一次运行:开工 → 每步一条进度 → 交结论;会话日志里第一条是任务说明;会话头分类 task、带任务信息,收尾在 vela/task-run-end")
    func completes() async throws {
        let (sessions, root) = try tempSessions("worker-complete")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("已新建一条备忘录")])
        let tools = FakeWorkerTools()
        let log = ProgressLog()
        let result = await runner(model, tools: tools, sessions: sessions)
            .run(task) { log.all.append($0) }
        #expect(result.outcome == .completed(conclusion: "已新建一条备忘录"))
        #expect(log.all == [.started(journalID: result.journalID), .stepStarted(tool: "click", detail: "", callID: "c1"),
                            .step(tool: "click", note: "click 完成", callID: "c1", detail: "", ok: true)])
        let journalID = try #require(result.journalID)
        #expect(tools.executed == ["click"])
        guard case .user(let first)? = model.requests.first?.items.first else { Issue.record("第一条不是任务说明"); return }
        #expect(first == "〔任务 t-1 · desktop〕\n打开备忘录新建一条")
        // 开场行换成了会话头:分类与任务档案在头的 vela 字段里(ADR-0033 第 11.3 节)
        let stored = await sessions.stored(kind: AgentSessions.taskKind)
        let header = try #require(stored.first?.header.vela)
        #expect(header.kind == AgentSessions.taskKind)
        #expect(header.taskRun == TaskRunHeader(taskID: "t-1", profile: "desktop", triggerSeq: 7, rootSeq: 3))
        // 收尾行换成了 vela/task-run-end 记录
        let events = try await sessions.events(of: journalID)
        let ends = records(events, .taskRunEnd).compactMap { decoded($0, as: TaskRunEnd.self) }
        #expect(ends == [TaskRunEnd(result: "completed", conclusion: "已新建一条备忘录")])
    }

    @Test("排队时附上的捎话:开工后第一个步边界就读到,结果里计读到 1 条")
    func noticeBeforeStart() async {
        let model = ControlledModel([ControlledModel.say("好")])
        let notice = WorkerAgentRunner.noticeMessage(id: "event:9", text: "顺便置顶")
        let result = await runner(model).run(task, notices: [notice]) { _ in }
        #expect(model.requests.count == 1)
        let texts = model.requests[0].items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
        #expect(texts.last == "〔主 Agent 捎话〕\n顺便置顶")
        #expect(result.noticesRead == 1)
        #expect(result.noticesUnread == 0)
    }

    @Test("运行中捎话:模型回话中到的话,下一步就带上,已走的步骤不作废")
    func noticeWhileRunning() async throws {
        let model = ControlledModel([ControlledModel.call("click"), ControlledModel.say("改好了")], holding: [1])
        let tools = FakeWorkerTools()
        let worker = runner(model, tools: tools)
        let run = Task { await worker.run(task) { _ in } }
        await model.waitForRequests(1)
        worker.steer(taskID: "t-1", WorkerAgentRunner.noticeMessage(id: "event:11", text: "换成红色"))
        model.release(1)
        let result = try #require(await TestWaits.value(run)) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(tools.executed == ["click"]) // 第一步照做
        #expect(model.requests.count == 2)
        let second = model.requests[1].items.compactMap { item -> String? in if case .user(let t) = item { t } else { nil } }
        #expect(second.last == "〔主 Agent 捎话〕\n换成红色")
        #expect(result.noticesRead == 1)
    }

    @Test("收尾时还在格里的捎话:计没读几条,原文记进收尾记录")
    func unreadNoticeCounted() async throws {
        let (sessions, root) = try tempSessions("worker-unread")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ControlledModel([ControlledModel.say("完成")], holding: [1])
        let worker = runner(model, sessions: sessions, maxSteps: 1)
        let run = Task { await worker.run(task) { _ in } }
        await model.waitForRequests(1)
        worker.steer(taskID: "t-1", WorkerAgentRunner.noticeMessage(id: "event:12", text: "来不及读的话"))
        model.release(1)
        let result = try #require(await TestWaits.value(run)) // 实现退化、运行不收尾时当场报红,而不是挂死
        // 最后一步模型已收口:插队格里的话由运行器清点,不再开一步
        #expect(result.noticesUnread == 1)
        let events = try await sessions.events(of: try #require(result.journalID))
        let ends = records(events, .taskRunEnd).compactMap { decoded($0, as: TaskRunEnd.self) }
        #expect(ends.first?.unreadNotices == ["〔主 Agent 捎话〕\n来不及读的话"])
    }

    @Test("停止:取消运行 → 交「已停止」;之后插队格已关")
    func stopped() async {
        let model = ControlledModel([ControlledModel.call("click")], holding: [1])
        let worker = runner(model)
        let run = Task { await worker.run(task) { _ in } }
        await model.waitForRequests(1)
        run.cancel()
        let result = await TestWaits.value(run) // 实现退化、停止收不回来时当场报红,而不是挂死
        #expect(result?.outcome == .failed(.stopped, detail: nil))
        #expect(!worker.steer(taskID: "t-1", WorkerAgentRunner.noticeMessage(id: "x", text: "晚了")))
    }

    @Test("不设步数上限:300 步各不相同的调用做完,照常交结论")
    func noStepLimit() async {
        let calls = (1...300).map { ControlledModel.call("click", ["ref": "e\($0)"], id: "c\($0)") }
        let model = ControlledModel(calls + [ControlledModel.say("都点完了")])
        let tools = FakeWorkerTools()
        // 不传 maxSteps:量的就是真机用的那个默认值
        let worker = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: tools, sensors: BlankScreenSensor(),
                                       approvals: TaskCardApprover(), permissions: PermissionState(),
                                       frontmostBundleID: { nil }, landing: { $0 })
        let result = await worker.run(task) { _ in }
        #expect(result.outcome == .completed(conclusion: "都点完了"))
        #expect(tools.executed.count == 300)
    }

    @Test("长任务中途做摘要后接着跑:窗口很小时压过一次,照常交结论")
    func compactsAndContinues() async throws {
        let (sessions, root) = try tempSessions("worker-compact")
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = CheckpointTemplate.sections.enumerated().map { "## \($0.offset + 1). \($0.element)\n无" }.joined(separator: "\n")
        let long = String(repeating: "话", count: 1_200)
        let calls = (1...8).map { AssistantMessage(text: long, calls: [ToolCall(id: "c\($0)", name: "click", args: ["ref": "e\($0)"])]) }
        let model = ControlledModel(calls + [ControlledModel.say("都点完了")])
        let tools = FakeWorkerTools()
        let compaction = SummaryCompaction(slimming: ToolResultSlimming(budget: ContextBudget(windowTokens: 8_000)),
                                           model: ControlledModel([ControlledModel.say(draft)]), modelName: "cheap", openingKept: 1)
        let worker = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: tools, sensors: BlankScreenSensor(),
                                       approvals: TaskCardApprover(), permissions: PermissionState(), frontmostBundleID: { nil },
                                       landing: { $0 }, sessions: sessions, modelName: "m", compactor: compaction)
        let result = try #require(await TestWaits.value(Task { await worker.run(task) { _ in } }))
        #expect(result.outcome == .completed(conclusion: "都点完了"))
        #expect(tools.executed.count == 8)
        let events = try await sessions.events(of: try #require(result.journalID))
        #expect(events.contains { $0.type == "compaction/summary" })
        // 压缩之后发给模型的:任务说明逐字还在第一条、有检查点、留下的每个调用都有结果
        let sent = try #require(model.requests.last?.items)
        #expect(sent.first == .user(WorkerAgentRunner.render(task)))
        #expect(sent.contains(.user(CheckpointTemplate.render(draft))))
        let called = sent.flatMap { if case .assistant(let reply) = $0 { reply.calls.map(\.id) } else { [String]() } }
        let answered = sent.compactMap { if case .toolResult(let id, _, _) = $0 { id } else { nil } }
        #expect(!called.isEmpty && called == answered)
    }

    @Test("步数用尽:交「步数用尽」的失败")
    func stepsExhausted() async {
        let model = ControlledModel([ControlledModel.call("click")])
        let result = await runner(model, maxSteps: 2).run(task) { _ in }
        guard case .failed(.stepsExhausted, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
    }

    @Test("原地打转:连环 look 被预算拦下 3 步,第 5 步收口,交「原地打转」的失败,收尾记 stuck;收尾一问多发一次不带工具的请求")
    func stuck() async throws {
        let (sessions, root) = try tempSessions("worker-stuck")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ControlledModel([ControlledModel.call("look", ["question": "图里是什么"])])
        let tools = FakeWorkerTools(names: ["click", "look"])
        let result = await runner(model, tools: tools, sessions: sessions).run(task) { _ in }
        guard case .failed(.stuck, let detail) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(detail?.contains("连着 3 步") == true)
        #expect(model.requests.count == 6) // 5 步空转 + 1 次收尾一问(ADR-0026 第 6 节)
        #expect(model.requests.last?.tools.isEmpty == true) // 收尾那一问不带工具
        #expect(tools.executed == ["look", "look"])
        let events = try await sessions.events(of: try #require(result.journalID))
        let ends = records(events, .taskRunEnd).compactMap { decoded($0, as: TaskRunEnd.self) }
        #expect(ends.first?.result == "failed")
        #expect(ends.first?.failureReason == "stuck")
    }

    @Test("只读规划档留下读图:只读,放行照问")
    func planningKeepsReadImage() {
        #expect(AgentProfile.planningTools.contains("read_image"))
    }

    @Test("放行:挂在任务卡上,进出「等放行」各一条进度;放行后接着做")
    func approvalOnCard() async throws {
        let approvals = TaskCardApprover()
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "ls"], id: "c1"), ControlledModel.say("列好了")])
        let log = ProgressLog()
        let worker = runner(model, approvals: approvals)
        let run = Task { await worker.run(task) { log.all.append($0) } }
        await TestWaits.first(of: approvals.$pending) { $0.map(\.taskID) == ["t-1"] }
        answerApproval(approvals, taskID: "t-1", approved: true)
        let result = try #require(await TestWaits.value(run)) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(result.outcome == .completed(conclusion: "列好了"))
        #expect(log.all == [.started(journalID: result.journalID), .stepStarted(tool: "run_script", detail: "ls", callID: "c1"),
                            .approvalPending, .approvalSettled,
                            .step(tool: "run_script", note: "run_script 完成", callID: "c1", detail: "ls", ok: true)])
    }

    @Test("放行被拒或等过时限:交「放行被拒」的失败")
    func approvalTimeout() async {
        let approvals = TaskCardApprover(timeout: .milliseconds(30))
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "ls"])])
        let result = await runner(model, approvals: approvals).run(task) { _ in }
        guard case .failed(.approvalDenied, _) = result.outcome else { Issue.record("\(result.outcome)"); return }
        #expect(approvals.pending.isEmpty)
    }

    @Test("改写 profile:只给 type_text、不看屏幕")
    func rewriteProfile() async {
        let model = ControlledModel([ControlledModel.call("type_text", ["text": "新文字"]), ControlledModel.say("已改写选中的文字")])
        let tools = FakeWorkerTools()
        let rewriteTask = WorkerTask(taskID: "t-2", kind: "rewrite", instruction: "改得正式些", triggerSeq: 1, rootSeq: 1)
        let result = await runner(model, tools: tools, profile: .rewrite).run(rewriteTask) { _ in }
        #expect(result.outcome == .completed(conclusion: "已改写选中的文字"))
        #expect(model.requests.allSatisfy { $0.tools.map(\.name) == ["type_text"] })
        #expect(model.requests.allSatisfy { request in
            !request.items.contains { if case .observation = $0 { true } else { false } }
        })
        #expect(model.requests[0].system == AgentProfile.rewrite.systemPrompt)
    }

    @Test("停止路径也清掉「等过时限」的记号,不留给同号的下一次")
    func stopClearsTimedOut() async throws {
        let approvals = TaskCardApprover(timeout: .milliseconds(10))
        // 同号任务上一次放行等过时限,记号没被取走
        #expect(await approvals.approver(for: "t-1").approve(reason: "r", alwaysRule: nil) == .denied)
        // 挂在模型那一步上停:不让这次运行走到放行、和 10ms 的放行时限赛跑
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "ls"])], holding: [1])
        let worker = runner(model, approvals: approvals)
        let run = Task { await worker.run(task) { _ in } }
        await model.waitForRequests(1)
        run.cancel()
        let result = await TestWaits.value(run) // 实现退化、停止收不回来时当场报红,而不是挂死
        #expect(result?.outcome == .failed(.stopped, detail: nil))
        #expect(!approvals.takeTimedOut(taskID: "t-1"))
    }

    // MARK: - 权限档与「始终允许」(ADR-0025)

    private func script(_ command: String, id: String = UUID().uuidString, then text: String = "好了") -> ControlledModel {
        ControlledModel([ControlledModel.call("run_script", ["command": command], id: id), ControlledModel.say(text)])
    }

    @Test("当面来的任务按对话窗口上的档:自动放行不问;标准档下清单里有的也不问;撤销后照旧问")
    func modesApplyToAttendedTasks() async {
        let permissions = PermissionState(alwaysRules: ["run-script:brew list"])
        permissions.setMode(.autoApprove)
        let autoLog = ProgressLog()
        let auto = await runner(script("rm -rf build"), permissions: permissions)
            .run(task, origin: .person) { autoLog.all.append($0) }
        #expect(auto.outcome == .completed(conclusion: "好了"))
        #expect(!autoLog.all.contains { if case .approvalPending = $0 { true } else { false } })

        permissions.setMode(.standard)
        let listedLog = ProgressLog()
        let listed = await runner(script("brew list"), permissions: permissions)
            .run(task, origin: .person) { listedLog.all.append($0) }
        #expect(listed.outcome == .completed(conclusion: "好了"))
        #expect(!listedLog.all.contains { if case .approvalPending = $0 { true } else { false } })

        permissions.replaceAlwaysRules([])
        let approvals = TaskCardApprover()
        let worker = runner(script("brew list"), approvals: approvals, permissions: permissions)
        let asked = Task { await worker.run(task, origin: .person) { _ in } }
        await TestWaits.first(of: approvals.$pending) { $0.count == 1 }
        answerApproval(approvals, taskID: "t-1", approved: true)
        let result = await TestWaits.value(asked) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(result?.outcome == .completed(conclusion: "好了"))
    }

    @Test("后台任务(Webhook、定时,以及没说来源的):不管档位与清单,照旧问,也不给「始终允许」")
    func unattendedTasksStayStrict() async {
        let permissions = PermissionState(alwaysRules: ["run-script:git status"])
        permissions.setMode(.autoApprove)
        for origin in [TaskOrigin.unattended, nil] {
            let approvals = TaskCardApprover()
            let worker = runner(script("git status"), approvals: approvals, permissions: permissions)
            let run = Task {
                if let origin { return await worker.run(task, origin: origin) { _ in } }
                return await worker.run(task) { _ in }
            }
            await TestWaits.first(of: approvals.$pending) { $0.count == 1 }
            #expect(approvals.pending.first?.alwaysScope == nil)
            answerApproval(approvals, taskID: "t-1", approved: true)
            let result = await TestWaits.value(run) // 实现退化、运行不收尾时当场报红,而不是挂死
            #expect(result?.outcome == .completed(conclusion: "好了"))
        }
    }

    @Test("点「始终允许」:规则进清单;会话日志里这一笔带「始终」,之后按清单过的另记一种")
    func alwaysAnswerRecorded() async throws {
        let (sessions, root) = try tempSessions("worker-always")
        defer { try? FileManager.default.removeItem(at: root) }
        let permissions = PermissionState()
        let approvals = TaskCardApprover()
        let model = ControlledModel([ControlledModel.call("run_script", ["command": "git status"], id: "c1"),
                                     ControlledModel.call("run_script", ["command": "git status -s"], id: "c2"),
                                     ControlledModel.say("好")])
        let worker = runner(model, approvals: approvals, sessions: sessions, permissions: permissions)
        let run = Task { await worker.run(task, origin: .person) { _ in } }
        await TestWaits.first(of: approvals.$pending) { $0.count == 1 }
        #expect(approvals.pending.first?.alwaysScope == "命令头「git status」")
        alwaysAllowApproval(approvals, taskID: "t-1")
        let result = try #require(await TestWaits.value(run)) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(result.outcome == .completed(conclusion: "好"))
        // 门控裁决记在会话日志的 vela/gate 记录里(ADR-0033 第 11.3 节)
        let events = try await sessions.events(of: try #require(result.journalID))
        let gates = records(events, .gate).compactMap { decoded($0, as: GateDecision.self) }
        #expect(gates.map(\.outcome) == [.approved, .alwaysAllowed])
        #expect(gates.map(\.always) == [true, nil])
        #expect(gates[1].ruleID == "run-script:git status")
        #expect(permissions.alwaysRules == ["run-script:git status"])
    }

    @Test("只读规划:目录里只剩只看不动的工具;动手的调用以失败回喂,不到门控、不弹审批")
    func planningMode() async {
        struct Mixed: ToolExecuting {
            let specs = ["click", "look", "list_apps", "run_script"].map { ToolSpec(name: $0, description: $0, parameters: []) }
            func execute(_ call: ToolCall) async throws -> ToolResult { .success("\(call.name) 完成") }
        }
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        let approvals = TaskCardApprover()
        let model = ControlledModel([ControlledModel.call("click", id: "c1"),
                                     ControlledModel.call("run_script", ["command": "ls"], id: "c2"),
                                     ControlledModel.call("look", id: "c3"), ControlledModel.say("只能看")])
        let log = ProgressLog()
        let worker = WorkerAgentRunner(profile: .desktop, occupancy: ScreenOccupancy(), model: model, tools: Mixed(), sensors: BlankScreenSensor(),
                                       approvals: approvals, permissions: permissions, frontmostBundleID: { nil }, landing: { $0 },
                                       modelName: "m", maxSteps: 30)
        let result = await worker.run(task, origin: .person) { log.all.append($0) }
        #expect(model.requests.allSatisfy { $0.tools.map(\.name) == ["look", "list_apps"] })
        #expect(log.all.contains { if case .step(let tool, let note, _, _, false) = $0 { tool == "click" && note.contains("只读规划档") } else { false } })
        #expect(log.all.contains { if case .step(let tool, let note, _, _, false) = $0 { tool == "run_script" && note.contains("只读规划档") } else { false } })
        #expect(log.all.contains { if case .step(let tool, let note, _, _, true) = $0 { tool == "look" && note == "look 完成" } else { false } })
        #expect(!log.all.contains { if case .approvalPending = $0 { true } else { false } })
        #expect(result.outcome == .completed(conclusion: "只能看"))
    }

    @Test("只读规划只管当面来的任务:后台任务的目录与执行照旧")
    func planningNotForUnattended() async throws {
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        let approvals = TaskCardApprover()
        let worker = runner(script("ls"), approvals: approvals, permissions: permissions)
        let run = Task { await worker.run(task) { _ in } }
        await TestWaits.first(of: approvals.$pending) { $0.count == 1 } // 后台任务照旧能跑脚本:弹了审批
        answerApproval(approvals, taskID: "t-1", approved: true)
        let result = await TestWaits.value(run) // 实现退化、运行不收尾时当场报红,而不是挂死
        #expect(result?.outcome == .completed(conclusion: "好了"))
    }
}

/// 按任务号找到挂着的请求、按编号答(ADR-0036 第 3.5 节;这件任务没挂着就什么都不做)
@MainActor
private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
}

/// 同上,「始终允许」
@MainActor
private func alwaysAllowApproval(_ approvals: TaskCardApprover, taskID: String) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: .always, from: .mac)
}
