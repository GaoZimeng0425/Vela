import AgentCore
import Foundation
import SessionCore
import StatusSurface
import Testing
import TestWaits
@testable import Session

/// 主 Agent 按配置跑(ADR-0037):与干活 Agent 同一种配置——系统提示词、工具名单、整篇引用的 skill、挂载的 MCP server;
/// 调 MCP 工具走同一张规则表(先放行才执行),只读规划档不调。假模型,断言发给模型的请求、工具有没有执行、放行中心。
@MainActor
@Suite("MainAgentProfile", .timeLimit(.minutes(5)))
struct MainAgentProfileTests {
    final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    /// 记下调用的假工具:目录是给的这几个名字,一律成功;数开工就绪了几次
    final class RecordingTools: ToolExecuting, @unchecked Sendable {
        let specs: [ToolSpec]
        private let lock = NSLock()
        private var ran: [String] = []
        private var ready = 0

        init(_ names: [String]) { specs = names.map { ToolSpec(name: $0, description: $0, parameters: []) } }

        var executed: [String] { lock.withLock { ran } }
        var preparations: Int { lock.withLock { ready } }

        func prepare() async { lock.withLock { ready += 1 } }

        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { ran.append(call.name) }
            return .success("\(call.name) 完成")
        }
    }

    /// 记下每次被要求渲染哪几个 skill 的正文
    final class SkillAsks: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [[String]] = []
        var names: [[String]] { lock.withLock { seen } }
        func note(_ names: [String]) { lock.withLock { seen.append(names) } }
    }

    struct Catalog: RuntimeContextProviding {
        func render() async -> String { "〔skill 目录〕" }
    }

    private func profile(prompt: String = "照配置来", tools: Set<String>? = nil, skills: [String] = [],
                         mcp: [String] = []) -> AgentProfile {
        AgentProfile(id: "main", summary: "一句话说明", systemPrompt: prompt, toolNames: tools,
                     observesScreen: false, usesScreen: false, skillNames: skills, mcpServers: mcp)
    }

    private func make(_ model: ControlledModel, tools: any ToolExecuting, profile: AgentProfile = .main,
                      feed: ChatFeed = ChatFeed(), skillCatalog: (any RuntimeContextProviding)? = nil,
                      skillText: @escaping @Sendable ([String]) async -> String = { _ in "" },
                      approvals: TaskCardApprover? = nil, permissions: PermissionState? = nil) -> MainAgentRunner {
        MainAgentRunner(profile: profile, model: model, tools: tools, status: Panel(), sessions: AgentSessions(),
                        modelName: "m", feed: feed, skillCatalog: skillCatalog, skillText: skillText,
                        approvals: approvals, permissions: permissions)
    }

    /// 内建提示词按这次拿得到的工具调整过的写法(没有看图工具时去掉那几句,与干活 Agent 同一个做法)
    private func builtinPrompt(_ names: [String]) -> String {
        WorkerPrompts.fitting(MainAgentPrompt.text, toolNames: names)
    }

    private func typed(_ n: Int) -> MainAgentInput {
        .person(id: "event:\(n)", source: .text, transcript: "第 \(n) 句")
    }

    private func taskResult(_ n: Int) -> MainAgentInput {
        .event(id: "event:\(n)", source: .task, title: "任务 t-\(n) 完成", body: "结论:好了", speaks: false)
    }

    /// 第 n 次请求(没有就 nil):断言失败时不至于越界崩掉,整套测试还能跑完
    private func request(_ model: ControlledModel, _ n: Int) -> ModelRequest? {
        model.requests.count > n ? model.requests[n] : nil
    }

    /// 一次请求里喂回去的工具结果
    private func toolResults(in request: ModelRequest?) -> [String] {
        (request?.items ?? []).compactMap { item in
            guard case .toolResult(_, _, let result) = item else { return nil }
            return result.detail
        }
    }

    private func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { message in
            guard case .notice(let text) = message.kind else { return nil }
            return text
        }
    }

    /// 等到主 Agent 名下挂出了放行(这一轮停在门控上)。没等到(等不下去了,已经记了一条失败)就替它拒掉:
    /// 别让这一轮一直挂在放行上,把整套测试拖到时限
    private func waitMainApproval(_ approvals: TaskCardApprover) async -> Bool {
        let shown = await TestWaits.untilOnMain { approvals.pending.map(\.taskID) == ["main"] }
        if !shown { answerApproval(approvals, taskID: "main", approved: false) }
        return shown
    }

    /// 等主 Agent 把收下的做完。它要是停在放行上(不该停的测试),到上限记一条失败并停掉这一轮——
    /// 等放行不响应取消,不停掉这一轮,整套测试就一直挂着
    private func settle(_ main: MainAgentRunner, sourceLocation: SourceLocation = #_sourceLocation) async {
        let finished = await TestWaits.value(Task { @MainActor in await main.settle() }, sourceLocation: sourceLocation)
        if finished == nil { main.stop() }
    }

    private func recordedGateDecisions(_ session: SessionLog?) -> [String] {
        (session?.snapshotEvents() ?? []).compactMap { event in
            guard case .plugin(let record) = event.data, record.type == VelaRecordType.gate.rawValue else { return nil }
            return record.data["outcome"]?.stringValue
        }
    }

    @Test("内建的主 Agent 是一份普通配置;不给配置时请求与以前逐字相同:内建提示词、工具原样带上、不接别的")
    func builtinProfile() async {
        #expect(AgentProfile.main == AgentProfile(id: "main", summary: AgentProfile.main.summary, systemPrompt: MainAgentPrompt.text,
                                                  observesScreen: .onDemand, usesScreen: false))
        #expect(AgentProfile.main.skillNames.isEmpty && AgentProfile.main.mcpServers.isEmpty && AgentProfile.main.toolNames == nil)
        #expect(!AgentProfile.builtinWorkers.contains { $0.id == "main" })
        let model = ControlledModel([ControlledModel.say("好")])
        let main = make(model, tools: RecordingTools(["click", "type_text"]))
        main.receive(typed(1))
        await settle(main)
        #expect(request(model, 0)?.system == builtinPrompt(["click", "type_text"]))
        #expect(request(model, 0)?.tools.map(\.name) == ["click", "type_text"])
    }

    @Test("配置里的系统提示词、整篇引用的 skill、挂载的 MCP server 都生效:每轮开工现读 skill 正文接在提示词后面,挂了 server 再接一段说明")
    func profileDrivesPrompt() async {
        let custom = profile(skills: ["a", "b"], mcp: ["pulse"])
        let model = ControlledModel([ControlledModel.say("好")])
        let asks = SkillAsks()
        let main = make(model, tools: RecordingTools(["click"]), profile: custom, skillText: { names in
            asks.note(names)
            return "〔skill〕正文"
        })
        main.receive(typed(1))
        await settle(main)
        #expect(request(model, 0)?.system == "照配置来〔skill〕正文" + MainAgentPrompt.mountedNote)
        #expect(asks.names == [["a", "b"]])
    }

    @Test("tools 写了名单就只给名单里的:目录只剩它们,名单外的调用以失败回喂、到不了工具(与干活 Agent 同一条链,先被目录核对挡下)")
    func toolWhitelist() async {
        let only = profile(tools: ["type_text"])
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("好")])
        let tools = RecordingTools(["click", "type_text"])
        let main = make(model, tools: tools, profile: only)
        main.receive(typed(1))
        await settle(main)
        #expect(request(model, 0)?.tools.map(\.name) == ["type_text"])
        #expect(tools.executed.isEmpty)
        #expect(toolResults(in: request(model, 1)) == ["这次运行里没有 click 这个工具:server 没连上,或它没有这个工具"]) // 目录核对先挡下
    }

    @Test("每轮开工让工具就绪一次(挂了 MCP 的这时才拉起 server、取工具清单);一轮里工具调了几次也只一次")
    func preparesEachTurn() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("好")])
        let tools = RecordingTools(["click"])
        let main = make(model, tools: tools)
        main.receive(typed(1))
        await settle(main)
        main.receive(typed(2))
        await settle(main)
        #expect(tools.preparations == 2)
    }

    @Test("调 MCP 工具与干活 Agent 同一个口径:先放行才执行,放行挂在主 Agent 名下;始终允许后这个工具换参数不再问;裁决记进这场对话")
    func mcpCallWaitsForApproval() async {
        let model = ControlledModel([ControlledModel.call("mcp__pulse__why", ["app": "Safari"], id: "c1"),
                                     ControlledModel.call("mcp__pulse__why", ["app": "Mail"], id: "c2"), ControlledModel.say("好了")])
        let tools = RecordingTools(["mcp__pulse__why"])
        let approvals = TaskCardApprover()
        let main = make(model, tools: tools, approvals: approvals, permissions: PermissionState())
        main.receive(typed(1))
        #expect(await waitMainApproval(approvals))
        #expect(tools.executed.isEmpty)
        #expect(approvals.pending.first?.reason.contains("pulse / why") == true)
        #expect(approvals.pending.first?.reason.contains("Safari") == true) // 参数原文上卡
        #expect(approvals.pending.first?.alwaysScope == "「pulse」的工具「why」")
        if let card = approvals.pending.first { _ = approvals.answer(requestID: card.requestID, decision: .always, from: .mac) }
        await settle(main)
        #expect(tools.executed == ["mcp__pulse__why", "mcp__pulse__why"])
        #expect(approvals.pending.isEmpty)
        #expect(recordedGateDecisions(main.session) == ["approved", "alwaysAllowed"])
    }

    @Test("拒绝:这一轮按放行被拒收尾——不执行、这一轮读进账的话不标「未处理」、提示「已取消:放行被拒」")
    func deniedEndsTurn() async {
        let model = ControlledModel([ControlledModel.call("mcp__pulse__why", id: "c1"), ControlledModel.say("不该再问模型")])
        let feed = ChatFeed()
        let tools = RecordingTools(["mcp__pulse__why"])
        let approvals = TaskCardApprover()
        let main = make(model, tools: tools, profile: profile(), feed: feed, approvals: approvals)
        main.receive(typed(1))
        #expect(await waitMainApproval(approvals))
        answerApproval(approvals, taskID: "main", approved: false)
        await settle(main)
        #expect(tools.executed.isEmpty)
        #expect(model.requests.count == 1)
        #expect(notices(feed) == ["已取消:放行被拒"])
        #expect(feed.messages.last?.mark != .unprocessed)
        #expect(recordedGateDecisions(main.session) == ["denied"])
    }

    @Test("没接放行中心的装配:要放行的调用一律按拒绝收尾,不直通")
    func noApproverDenies() async {
        let model = ControlledModel([ControlledModel.call("mcp__pulse__why", id: "c1"), ControlledModel.say("不该再问模型")])
        let feed = ChatFeed()
        let tools = RecordingTools(["mcp__pulse__why"])
        let main = make(model, tools: tools, profile: profile(), feed: feed)
        main.receive(typed(1))
        await settle(main)
        #expect(tools.executed.isEmpty)
        #expect(model.requests.count == 1)
        #expect(notices(feed) == ["已取消:放行被拒"])
    }

    @Test("只读规划档:查能发哪些事件照常,不弹放行")
    func readOnlyListsEvents() async {
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        let model = ControlledModel([ControlledModel.call(EventTools.list, id: "c1"), ControlledModel.say("好")])
        let tools = RecordingTools([EventTools.list])
        let main = make(model, tools: tools, permissions: permissions)
        main.receive(typed(1))
        await settle(main)
        #expect(tools.executed == [EventTools.list])
    }

    @Test("只读规划档:挂着的 MCP 工具与插件动作调不了、也不弹放行,动作选了直接允许也一样;自己的工具照常",
          arguments: ["mcp__pulse__why", EventTools.send])
    func readOnlyBlocksMCP(tool: String) async {
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        permissions.choose(.allow, for: "plugin-action:box/send")
        let model = ControlledModel([ControlledModel.call(tool, id: "c1"), ControlledModel.call("edit_memory", ["line": "记住"], id: "c2"),
                                     ControlledModel.say("好")])
        let tools = RecordingTools([tool, "edit_memory"])
        let approvals = TaskCardApprover()
        let main = make(model, tools: tools, approvals: approvals, permissions: permissions)
        main.receive(typed(1))
        await settle(main)
        #expect(tools.executed == ["edit_memory"])
        #expect(approvals.pending.isEmpty)
        #expect(toolResults(in: request(model, 1)).first?.contains("只读规划档") == true)
        #expect(toolResults(in: request(model, 1)).first?.contains(tool) == true)
    }

    @Test("权限档跟着 Agent 走:自动放行档下,用户的话开的轮与任务结果开的轮都不问就过")
    func permissionModeAppliesToEveryTurn() async {
        let permissions = PermissionState()
        permissions.setMode(.autoApprove)
        let model = ControlledModel([ControlledModel.call("mcp__pulse__why", id: "c1"), ControlledModel.say("好"),
                                     ControlledModel.call("mcp__pulse__why", id: "c2"), ControlledModel.say("好了")])
        let tools = RecordingTools(["mcp__pulse__why"])
        let approvals = TaskCardApprover()
        let main = make(model, tools: tools, approvals: approvals, permissions: permissions)
        main.receive(typed(1))
        await settle(main)
        #expect(tools.executed == ["mcp__pulse__why"])
        #expect(approvals.pending.isEmpty)
        #expect(recordedGateDecisions(main.session) == ["autoApproved"])

        main.receive(taskResult(2))
        await settle(main)
        #expect(approvals.pending.isEmpty)
        #expect(tools.executed == ["mcp__pulse__why", "mcp__pulse__why"])
        #expect(recordedGateDecisions(main.session) == ["autoApproved", "autoApproved"])
    }

    @Test("编出来的 MCP 工具名:以失败回喂,不弹放行")
    func inventedNameNeverAsks() async {
        let model = ControlledModel([ControlledModel.call("mcp__pulse__nope", id: "c1"), ControlledModel.say("好")])
        let tools = RecordingTools(["mcp__pulse__why"])
        let approvals = TaskCardApprover()
        let main = make(model, tools: tools, approvals: approvals)
        main.receive(typed(1))
        await settle(main)
        #expect(tools.executed.isEmpty)
        #expect(approvals.pending.isEmpty)
    }

    @Test("/reload 换配置:在跑的那一轮(连着的几次请求)用开工时那一刻的跑完,下一轮用新的提示词与工具;配置没变就什么都不换")
    func replaceTakesEffectNextTurn() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("第一轮"), ControlledModel.say("第二轮")],
                                    holding: [1])
        let main = make(model, tools: RecordingTools(["click"]))
        main.receive(typed(1))
        await model.waitForRequests(1)
        let unchanged = main.replace(AgentProfile.main) { _ in RecordingTools(["不该用上"]) }
        #expect(!unchanged)
        let changed = main.replace(profile(prompt: "新提示词")) { _ in RecordingTools(["type_text"]) }
        #expect(changed)
        model.release(1)
        await settle(main)
        #expect(model.requests.count == 2) // 第一轮:调用,加上读到工具结果之后的回复
        #expect(request(model, 0)?.system == builtinPrompt(["click"]))
        #expect(request(model, 1)?.system == builtinPrompt(["click"])) // 在跑的这一轮照旧用开工时那一刻的
        #expect(request(model, 1)?.tools.map(\.name) == ["click"])

        main.receive(typed(2))
        await settle(main)
        #expect(model.requests.count == 3)
        #expect(request(model, 2)?.system == "新提示词")
        #expect(request(model, 2)?.tools.map(\.name) == ["type_text"])
        #expect(main.profile.systemPrompt == "新提示词")
    }

    @Test("/reload 换成带工具名单的配置:下一轮工具目录只剩名单里的(名单外的调用到不了工具)")
    func replaceAppliesToolWhitelist() async {
        let model = ControlledModel([ControlledModel.call("click", id: "c1"), ControlledModel.say("好")])
        let main = make(model, tools: RecordingTools(["click", "type_text"]))
        main.replace(profile(tools: ["type_text"])) { _ in RecordingTools(["click", "type_text"]) }
        main.receive(typed(1))
        await settle(main)
        #expect(request(model, 0)?.tools.map(\.name) == ["type_text"])
        #expect(toolResults(in: request(model, 1)) == ["这次运行里没有 click 这个工具:server 没连上,或它没有这个工具"])
    }

    @Test("skill 目录跟着 load_skill 走:这一轮的工具清单里有它,才把目录接在系统提示词末尾")
    func catalogFollowsTool() async {
        let model = ControlledModel([ControlledModel.say("好")])
        let withTool = make(model, tools: RecordingTools(["click", "load_skill"]), skillCatalog: Catalog())
        withTool.receive(typed(1))
        await settle(withTool)
        #expect(request(model, 0)?.system == builtinPrompt(["click", "load_skill"]) + "〔skill 目录〕")

        let without = make(model, tools: RecordingTools(["click", "load_skill"]), profile: profile(tools: ["click"]), skillCatalog: Catalog())
        without.receive(typed(1))
        await settle(without)
        #expect(request(model, 1)?.system == "照配置来")
    }
}

/// 按任务号找到挂着的请求、按编号答(ADR-0036 第 3.5 节;这件任务没挂着就什么都不做)
@MainActor
private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
}
