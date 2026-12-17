import Foundation
import Testing
import AgentCore
@testable import Session

/// 干活 Agent 的挂载(ADR-0016 第 3 条、ADR-0018):开工前让工具就绪、skill 接在系统提示词后面、
/// 白名单带通配、只读规划档挡住 MCP 工具。
@MainActor
@Suite("干活 Agent:挂载", .timeLimit(.minutes(1)))
struct WorkerMountTests {
    private let task = WorkerTask(taskID: "t-1", kind: "desktop", instruction: "列一下文件", triggerSeq: 7, rootSeq: 3)

    /// 开工时才多出工具的假执行器(模拟 MCP:开工前拉起 server、取到清单)
    final class LateTools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var mounted = false
        private var prepared = 0
        private var calls: [String] = []
        let local = [ToolSpec(name: "click", description: "点击", parameters: [])]
        let remote = [ToolSpec(name: "mcp__lab__echo", description: "回声", parameters: [])]

        var specs: [ToolSpec] { lock.withLock { mounted ? local + remote : local } }
        func prepare() async { lock.withLock { prepared += 1; mounted = true } }
        func execute(_ call: ToolCall) async throws -> ToolResult {
            lock.withLock { calls.append(call.name) }
            return .success("\(call.name) 完成")
        }
        var prepareCount: Int { lock.withLock { prepared } }
        var executed: [String] { lock.withLock { calls } }
    }

    /// 全放行的门控(这些测试看的不是放行,等放行没人点会把测试挂到超时)
    struct PassThroughGate: GateKeeping {
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict { .pass }
    }

    /// 把问到的调用记下来、一律要放行的门控(这些测试里没人点放行:到得了它的调用会把测试挂到超时,所以只用来证明「没问到」)
    final class AskingGate: GateKeeping, @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
            lock.withLock { names.append(call.name) }
            return .confirm(ruleID: "ask", reason: "放行?")
        }
        var asked: [String] { lock.withLock { names } }
    }

    final class SkillCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [[String]] = []
        func render(_ requested: [String]) -> String {
            lock.withLock { names.append(requested) }
            return "\n\n## skill:\(requested.joined(separator: ","))\n照这个做"
        }
        var asked: [[String]] { lock.withLock { names } }
    }

    private func runner(_ model: ControlledModel, tools: any ToolExecuting, profile: AgentProfile,
                        skills: SkillCounter, permissions: PermissionState = PermissionState(),
                        gate: any GateKeeping = PassThroughGate()) -> WorkerAgentRunner {
        WorkerAgentRunner(profile: profile, model: model, tools: tools, sensors: BlankScreenSensor(),
                          approvals: TaskCardApprover(), permissions: permissions, frontmostBundleID: { nil },
                          landing: { $0 }, gate: gate, modelName: "m",
                          skillText: { await skills.render($0) })
    }

    @Test("开工前让工具就绪:就绪后才多出来的工具进了这次运行的目录,模型看得到、调得到")
    func preparedToolsJoinTheCatalog() async {
        let model = ControlledModel([ControlledModel.call("mcp__lab__echo"), ControlledModel.say("完成")])
        let tools = LateTools()
        let skills = SkillCounter()
        let result = await runner(model, tools: tools, profile: .desktop, skills: skills).run(task, inbox: AgentInbox()) { _ in }
        #expect(result.outcome == .completed(conclusion: "完成"))
        #expect(tools.prepareCount == 1)
        #expect(tools.executed == ["mcp__lab__echo"])
        #expect(model.requests.first?.tools.map(\.name) == ["click", "mcp__lab__echo"])
        #expect(skills.asked.isEmpty)  // 没引用 skill 就不去读
    }

    @Test("skill:profile 引用的名字交给组装根渲染,渲染结果接在系统提示词后面")
    func skillsAppendToSystemPrompt() async {
        let model = ControlledModel([ControlledModel.say("好")])
        let skills = SkillCounter()
        let profile = AgentProfile(id: "git", summary: "管仓库", systemPrompt: "你是管仓库的。", skillNames: ["commit-style", "pr"])
        _ = await runner(model, tools: LateTools(), profile: profile, skills: skills).run(task, inbox: AgentInbox()) { _ in }
        #expect(skills.asked == [["commit-style", "pr"]])
        #expect(model.requests.first?.system == "你是管仓库的。\n\n## skill:commit-style,pr\n照这个做")
    }

    @Test("白名单:名字带尾部 * 的按前缀对;没对上的不进目录、调了以失败回喂;就绪交给内层")
    func allowlistWildcard() async throws {
        let inner = LateTools()
        let limited = AllowlistedTools(inner: inner, names: ["click", "mcp__lab__*"])
        #expect(limited.specs.map(\.name) == ["click"])  // 还没就绪
        await limited.prepare()
        #expect(inner.prepareCount == 1)
        #expect(limited.specs.map(\.name) == ["click", "mcp__lab__echo"])
        #expect(try await limited.execute(ToolCall(id: "", name: "mcp__lab__echo")).ok)
        #expect(try await limited.execute(ToolCall(id: "", name: "click")).ok)
        let refused = try await limited.execute(ToolCall(id: "", name: "run_script"))
        #expect(!refused.ok)
        #expect(refused.detail.contains("run_script"))
        #expect(inner.executed == ["mcp__lab__echo", "click"])

        let exact = AllowlistedTools(inner: inner, names: ["click"])
        #expect(exact.specs.map(\.name) == ["click"])
        #expect(try await !exact.execute(ToolCall(id: "", name: "mcp__lab__echo")).ok)
        let otherServer = AllowlistedTools(inner: inner, names: ["mcp__other__*"])
        #expect(otherServer.specs.isEmpty)
    }

    @Test("只读规划档:MCP 工具不进目录,调了以失败回喂,到不了门控(不弹审批)")
    func planningModeBlocksMCP() async {
        let model = ControlledModel([ControlledModel.call("mcp__lab__echo"), ControlledModel.say("做不了")])
        let tools = LateTools()
        let permissions = PermissionState()
        permissions.setMode(.readOnly)
        // 只读规划档只管当面来的任务(ADR-0025),所以按「当面」起这次运行
        let result = await runner(model, tools: tools, profile: .desktop, skills: SkillCounter(), permissions: permissions)
            .run(task, inbox: AgentInbox(), origin: .person) { _ in }
        #expect(result.outcome == .completed(conclusion: "做不了"))
        #expect(tools.executed.isEmpty)
        #expect(model.requests.first?.tools.map(\.name) == [])
        let fed = model.requests.last?.items.compactMap { item -> String? in
            if case .toolResult(_, _, let result) = item { return result.detail } else { return nil }
        }
        #expect(fed?.last?.contains("只读规划档") == true)
    }

    @Test("模型编出来的工具名(看着像 MCP 工具):目录里没有,以失败回喂——不问门控、不弹审批")
    func hallucinatedToolSkipsGate() async {
        let model = ControlledModel([ControlledModel.call("mcp__lab__ghost"), ControlledModel.say("没有这个工具")])
        let gate = AskingGate()
        let tools = LateTools()
        let result = await runner(model, tools: tools, profile: .desktop, skills: SkillCounter(), gate: gate)
            .run(task, inbox: AgentInbox()) { _ in }
        #expect(result.outcome == .completed(conclusion: "没有这个工具"))
        #expect(gate.asked.isEmpty)
        #expect(tools.executed.isEmpty)
        let fed = model.requests.last?.items.compactMap { item -> String? in
            if case .toolResult(_, _, let result) = item { return result.detail } else { return nil }
        }
        #expect(fed?.last?.contains("没有 mcp__lab__ghost 这个工具") == true)
    }
}
