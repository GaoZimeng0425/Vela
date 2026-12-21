import AgentCore
import Darwin
import Foundation
import MCPServer
import Session
import SessionCore
import Testing
@testable import Vela

/// 「Agent 配置」页的页面数据(ADR-0038):保存后读回来的换上、agent 与 skill 的改动走一次重新加载、删除没成留在页面上。
/// 页面数据在主线程上,测试里每次读都经 `read` 过去
@Suite("AgentConfigSettingsModel", .timeLimit(.minutes(1)))
struct AgentConfigSettingsModelTests {
    @MainActor
    private final class Reloader {
        private(set) var count = 0

        func run() async -> String {
            count += 1
            return "已重新加载:第 \(count) 次"
        }
    }

    /// 记下移进废纸篓的路径,把东西挪到一边;`refuses` 设了就移不进去
    private final class Trash: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        var refuses = false

        func take(_ url: URL) throws {
            if refuses { throw CocoaError(.fileWriteNoPermission) }
            lock.withLock { entries.append(url.path) }
            try FileManager.default.removeItem(at: url)
        }

        var paths: [String] { lock.withLock { entries } }
    }

    private struct Rig {
        let dir: URL
        let trash: Trash
        let model: AgentConfigSettingsModel
        let reloader: Reloader
    }

    private struct Shown {
        let mcp: MCPConfigLoad
        let hooks: HookConfigLoad
        let skills: [String]
        let agentFiles: Set<String>
        let agentIDs: [String]
        let mcpProblems: [String]
        let hookProblems: [String]
        let reloadSummary: String?
        let failures: [String]
        let reloads: Int
    }

    /// 页面此刻显示的各项,一次读齐
    @MainActor
    private func shown(_ rig: Rig) -> Shown {
        Shown(mcp: rig.model.mcp, hooks: rig.model.hooks, skills: rig.model.skills.skills.map(\.name), agentFiles: rig.model.agentFiles,
              agentIDs: rig.model.agents.profiles.map(\.id), mcpProblems: rig.model.mcpProblems, hookProblems: rig.model.hookProblems,
              reloadSummary: rig.model.reloadSummary, failures: rig.model.failures, reloads: rig.reloader.count)
    }

    @MainActor
    private func makeRig() throws -> Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-agent-config-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mcp = MCPMounting(configURL: dir.appendingPathComponent("mcp.json")) { _ in }
        let hooks = HookMounting(configURL: dir.appendingPathComponent("hooks.json"), client: mcp.client,
                                 mcpConfig: { mcp.loadConfig() }, announce: { _ in })
        let trash = Trash()
        let store = AgentConfigStore(agentsDirectory: dir.appendingPathComponent("agents"), skillsDirectory: dir.appendingPathComponent("skills"),
                                     trash: { try trash.take($0) })
        let reloader = Reloader()
        let model = AgentConfigSettingsModel(mcp: mcp, hooks: hooks, store: store, reload: { await reloader.run() })
        return Rig(dir: dir, trash: trash, model: model, reloader: reloader)
    }

    /// 系统临时目录有 /var 与 /private/var 两种写法,比路径前先统一
    private func plain(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    private let event = HookWire.eventNames[0]
    private let server = MCPServerConfig(name: "files", transport: .stdio(command: "npx", args: ["server"], env: ["KEY": "值"]))
    private let broken = MCPConfig(servers: [MCPServerConfig(name: "x", transport: .stdio(command: "", args: [], env: [:]))])
    private let rule = HookRule(event: HookWire.eventNames[0], action: .mcpTool(server: "files", tool: "check", input: nil),
                                timeout: HookWire.defaultTimeout, blockOnFailure: true)

    @Test("添加时查重:MCP server 按名字、钩子规则按身份(事件、server、工具);换了其中一样的算新的一条")
    func addingChecksDuplicates() async throws {
        let rig = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        await rig.model.refresh()
        let fresh = await (rig.model.newServerProblems(name: "files"), rig.model.newRuleProblems(rule))
        #expect(fresh.0.isEmpty && fresh.1.isEmpty)

        guard case .success = await rig.model.save(mcp: MCPConfig(servers: [server])),
              case .success = await rig.model.save(hooks: HookConfig(rules: [rule])) else { Issue.record("合格的没存上"); return }
        let taken = await (rig.model.newServerProblems(name: "files"), rig.model.newServerProblems(name: "other"),
                           rig.model.newRuleProblems(rule))
        #expect(taken.0 == ["已经有「files」这个 MCP server 了,要改它请点它的「编辑」"])
        #expect(taken.1.isEmpty)
        #expect(taken.2 == ["这个事件上已经有 MCP:files/check 这一条了,要改它请点它的「编辑」"])

        let another = HookRule(event: HookWire.eventNames[1], action: .mcpTool(server: "files", tool: "check", input: nil),
                               timeout: HookWire.defaultTimeout, blockOnFailure: false)
        let others = await (rig.model.newRuleProblems(HookRule(event: event, action: .mcpTool(server: "files", tool: "format", input: nil),
                                                                 timeout: HookWire.defaultTimeout, blockOnFailure: false)),
                            rig.model.newRuleProblems(another))
        #expect(others.0.isEmpty && others.1.isEmpty)
    }

    @Test("保存 MCP server 与钩子规则:写进文件,读回来的换上,不走重新加载;不合格的带回原因,页面与文件都不动")
    func savesMCPServersAndRules() async throws {
        let rig = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        await rig.model.refresh()
        var state = await shown(rig)
        #expect(state.agentFiles.isEmpty && state.mcp.origin == .none && state.hooks.origin == .none && state.reloads == 0)

        let config = MCPConfig(servers: [server])
        guard case .success = await rig.model.save(mcp: config) else { Issue.record("合格的没存上"); return }
        let rules = HookConfig(rules: [HookRule(event: event, action: .mcpTool(server: "files", tool: "check", input: nil),
                                                timeout: HookWire.defaultTimeout, blockOnFailure: true)])
        guard case .success = await rig.model.save(hooks: rules) else { Issue.record("合格的没存上"); return }
        state = await shown(rig)
        #expect(state.mcp.origin == .file && state.mcp.config == config)
        #expect(state.hooks.origin == .file && state.hooks.config == rules)
        #expect(state.reloads == 0)

        guard case .failure(let error) = await rig.model.save(mcp: broken) else { Issue.record("不合格的居然存上了"); return }
        #expect(error.texts == MCPConfig.fileProblems(broken))
        state = await shown(rig)
        #expect(state.mcp.config == config && state.reloads == 0)
    }

    @Test("保存 agent 的配置文件、新建与删除 skill:写完走一次重新加载,摘要与清单跟着换;没写成的不走")
    func savesAgentsAndSkills() async throws {
        let rig = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        await rig.model.refresh()

        let draft = AgentProfileFile.Draft(summary: "管 Git 仓库", systemPrompt: "你是……", tools: .only(["run_script"]))
        guard case .success = await rig.model.save(agent: "git", draft: draft) else { Issue.record("合格的没存上"); return }
        var state = await shown(rig)
        #expect(state.reloads == 1 && state.reloadSummary == "已重新加载:第 1 次")
        #expect(state.agentFiles == ["git"] && state.agentIDs.contains("git"))

        // 不合格的(新 agent 没写说明):带回读的那一套的话,不重新加载
        guard case .failure(let error) = await rig.model.save(agent: "blank", draft: AgentProfileFile.Draft(systemPrompt: "p")) else {
            Issue.record("不合格的居然存上了")
            return
        }
        #expect(error.texts.contains { $0.hasPrefix("新 agent 要有 summary") })
        state = await shown(rig)
        #expect(state.reloads == 1 && state.agentFiles == ["git"])

        guard case .success = await rig.model.createSkill(name: "unslop") else { Issue.record("skill 没建成"); return }
        state = await shown(rig)
        #expect(state.reloads == 2 && state.reloadSummary == "已重新加载:第 2 次" && state.skills == ["unslop"])
        let skillFile = await rig.model.store.skillsDirectory.appendingPathComponent("unslop.md").path
        let unslop = try #require(await rig.model.skills.skill(named: "unslop"))

        guard case .success = await rig.model.deleteSkill(unslop) else { Issue.record("skill 没删掉"); return }
        state = await shown(rig)
        #expect(state.reloads == 3 && state.skills.isEmpty)
        #expect(rig.trash.paths.map(plain) == [plain(skillFile)])

        // 删不掉的:文件还在,不重新加载,原因留在页面上
        rig.trash.refuses = true
        guard case .failure(let failure) = await rig.model.deleteAgentFile(id: "git") else { Issue.record("删不掉的居然删了"); return }
        let reason = "移进废纸篓没成:\(CocoaError(.fileWriteNoPermission).localizedDescription)"
        #expect(failure.texts == [reason])
        state = await shown(rig)
        #expect(state.reloads == 3 && state.agentFiles == ["git"])
        await rig.model.report(failure: failure)
        state = await shown(rig)
        #expect(state.failures == [reason])
        // 下一次做成就把这句清掉
        guard case .success = await rig.model.createSkill(name: "commit-style") else { Issue.record("skill 没建成"); return }
        state = await shown(rig)
        #expect(state.failures.isEmpty)
    }

    @Test("页面跟着文件走:手改了 agent 的配置,重读一遍就看得到;mcp.json 被手改坏了列出问题、留着上一份有效的,在这里保存会覆盖它")
    func followsFiles() async throws {
        let rig = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        let config = MCPConfig(servers: [server])
        guard case .success = await rig.model.save(mcp: config) else { Issue.record("合格的没存上"); return }

        // 手改:直接往目录里放文件
        let (agentsDirectory, notesFile) = await (rig.model.store.agentsDirectory, rig.model.store.agentFileURL(id: "notes"))
        try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        try Data(#"{"summary": "记笔记", "systemPrompt": "你是……"}"#.utf8).write(to: notesFile)
        var state = await shown(rig)
        #expect(!state.agentIDs.contains("notes"))
        await rig.model.refresh()
        state = await shown(rig)
        #expect(state.agentIDs.contains("notes") && state.agentFiles == ["notes"])

        try RegularFile.write(Data("{不是 JSON".utf8), to: rig.dir.appendingPathComponent("mcp.json"))
        await rig.model.refresh()
        state = await shown(rig)
        #expect(state.mcpProblems.count == 1 && state.mcp.config == config)
        guard case .success = await rig.model.save(mcp: config) else { Issue.record("合格的没存上"); return }
        state = await shown(rig)
        #expect(state.mcpProblems.isEmpty && state.mcp.origin == .file)

        // hooks.json 被手改坏了:同样留着上一份有效的、列出问题,在这里保存会覆盖它
        let rules = HookConfig(rules: [rule])
        guard case .success = await rig.model.save(hooks: rules) else { Issue.record("合格的没存上"); return }
        try RegularFile.write(Data("{不是 JSON".utf8), to: rig.dir.appendingPathComponent("hooks.json"))
        await rig.model.refresh()
        state = await shown(rig)
        #expect(state.hookProblems.count == 1 && state.hooks.config == rules)
        guard case .success = await rig.model.save(hooks: rules) else { Issue.record("合格的没存上"); return }
        state = await shown(rig)
        #expect(state.hookProblems.isEmpty && state.hooks.origin == .file)
    }

    @Test("页面上的「重新加载」走同一条路:摘要换上")
    func reloadNow() async throws {
        let rig = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.dir) }
        await rig.model.refresh()
        await rig.model.reloadNow()
        let state = await shown(rig)
        #expect(state.reloads == 1 && state.reloadSummary == "已重新加载:第 1 次")
    }

    @Test("设置页:叫「Agent 配置」,排在模型之后、Webhook 与定时之前")
    func page() {
        let pages = SettingsPage.allCases
        #expect(SettingsPage.agentConfig.title == "Agent 配置")
        #expect(!SettingsPage.agentConfig.symbol.isEmpty)
        #expect(pages.firstIndex(of: .agentConfig) == pages.firstIndex(of: .models).map { $0 + 1 })
        #expect(pages.firstIndex(of: .triggers) == pages.firstIndex(of: .agentConfig).map { $0 + 1 })
    }
}
