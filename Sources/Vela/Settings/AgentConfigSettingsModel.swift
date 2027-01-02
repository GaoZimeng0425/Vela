import Combine
import Foundation
import MCPServer
import Session

/// 「Agent 配置」页的数据(ADR-0038):四份配置最近一次读进来的结果,与保存。
/// 页面只读它;写文件只经这里的方法,别处没有第二个写入口。
/// 保存后立刻生效:MCP server 的定义与钩子规则重读一遍;agent 的配置文件与 skill 改了走一次重新加载(同对话窗口里的 /reload)
@MainActor
final class AgentConfigSettingsModel: ObservableObject {
    @Published private(set) var mcp: MCPConfigLoad
    @Published private(set) var hooks: HookConfigLoad
    @Published private(set) var agents: AgentProfileStore.Loaded
    @Published private(set) var skills: SkillLibrary.Loaded
    /// `~/.vela/agents` 里有哪些配置文件(内建的没有文件;读不出的也在内)
    @Published private(set) var agentFiles: Set<String> = []
    /// 保存进行中(写文件、重新加载)
    @Published private(set) var saving = false
    /// 最近一次重新加载的摘要(同对话窗口里 /reload 给的那一句);在这个页面上还没重新加载过是 nil
    @Published private(set) var reloadSummary: String?
    /// 删除没成的原因;文件没动
    @Published private(set) var failures: [String] = []

    /// MCP server 那几行的网页登录
    let logins: MCPLoginModel

    /// 现在的模型设置(编辑弹窗的模型下拉,ADR-0047)
    var modelConfig: () -> ModelConfig = {
        if case .loaded(let config) = ModelConfigStore(defaults: .standard).load() { config } else { ModelConfig() }
    }

    private let mcpSource: MCPMounting
    private let hookSource: HookMounting
    let store: AgentConfigStore
    private let reload: @MainActor () async -> String

    init(mcp: MCPMounting, hooks: HookMounting, store: AgentConfigStore, reload: @escaping @MainActor () async -> String) {
        logins = MCPLoginModel(source: mcp)
        mcpSource = mcp
        hookSource = hooks
        self.store = store
        self.reload = reload
        self.mcp = MCPConfigLoad(config: .empty, origin: .none, problems: [])
        self.hooks = HookConfigLoad(config: .empty, origin: .none, problems: [], generation: 0)
        agents = AgentProfileStore.Loaded(profiles: [], problems: [], added: [])
        skills = SkillLibrary.Loaded()
    }

    /// 组装根用的:接上 `~/.vela` 下的两个目录,重新加载走 /reload 那一条路;建好就读一遍
    static func live(mcp: MCPMounting, hooks: HookMounting,
                     reload: @escaping @MainActor () async -> String) -> AgentConfigSettingsModel {
        let model = AgentConfigSettingsModel(mcp: mcp, hooks: hooks, store: .live(), reload: reload)
        Task { await model.refresh() }
        return model
    }

    /// 文件在、但没采用(写错了):页面把问题列出来
    var mcpProblems: [String] { mcp.origin == .previous ? mcp.problems : [] }
    var hookProblems: [String] { hooks.origin == .previous ? hooks.problems : [] }
    var skillProblems: [String] { skills.problems }

    /// 新建一个 agent 时名字能不能用(按最近一次读到的文件清单)
    func newAgentProblems(id: String) -> [String] { store.newAgentProblems(id: id, existing: agentFiles) }

    /// 新建一个 skill 时名字能不能用
    func newSkillProblems(name: String) -> [String] { store.newSkillProblems(name: name) }

    /// 新建一个 MCP server 时名字能不能用:与现在生效的定义重名的,要改请点它的「编辑…」。
    /// 添加弹窗是从空白表单填的,让它保存会把原先的命令、参数、密钥整个顶掉
    func newServerProblems(name: String) -> [String] {
        mcp.config.servers.contains { $0.name == name } ? ["已经有「\(name)」这个 MCP server 了,要改它请点它的「编辑…」"] : []
    }

    /// 新建一条钩子规则时身份能不能用:这个事件上已经有同一条(同一个 server 的同一个工具,或同一条命令),要改请点它的「编辑…」
    func newRuleProblems(_ rule: HookRule) -> [String] {
        hooks.config.rules.contains { $0.identity == rule.identity }
            ? ["这个事件上已经有 \(rule.hookName) 这一条了,要改它请点它的「编辑…」"] : []
    }

    /// 现在读四份配置(打开页面时对一遍,文件手改了跟着变)。读盘放后台,不卡主线程
    func refresh() async {
        let (mcp, hooks, agents, skills, agentFiles) = await Task.detached { [mcpSource, hookSource, store] in
            (mcpSource.load(), hookSource.load(), store.readAgents(), store.readSkills(), store.agentFileIDs())
        }.value
        self.mcp = mcp
        self.hooks = hooks
        self.agents = agents
        self.skills = skills
        self.agentFiles = agentFiles
        await logins.refresh()
    }

    /// 在这个页面上重新加载一次(同对话窗口里的 /reload):文件手改了 agent 配置或 skill 之后点它
    func reloadNow() async {
        saving = true
        defer { saving = false }
        await reloadAll()
    }

    /// 保存 MCP server 的定义:写进 mcp.json,重读,断开已开的 server(之后用到按新配置重新拉起)
    func save(mcp config: MCPConfig, storing names: Set<String> = []) async -> Result<Void, ConfigFileSaveError> {
        await performing { [mcpSource] in
            switch await mcpSource.save(config, storing: names) {
            case .success(let load): self.mcp = load
            case .failure(let error): return .failure(error)
            }
            await logins.refresh()
            return .success(())
        }
    }

    /// mcp.json 里还有几处密钥是明文
    var plaintextSecretCount: Int { mcp.origin == .file ? mcp.config.plaintextSecrets().count : 0 }

    /// 用户点了「存进钥匙串」:把明文的都搬进去;没搬成的原因留在页面上,内容换成文件此刻的(打开页面之后可能被手改过)
    func storeSecrets() async {
        let result = await performing { [mcpSource] in
            switch await mcpSource.storeSecrets() {
            case .success(let load): self.mcp = load
            case .failure(let error):
                self.mcp = await Task.detached { mcpSource.load() }.value
                return .failure(error)
            }
            return .success(())
        }
        if case .failure(let error) = result { report(failure: error) }
    }

    /// 保存钩子规则:写进 hooks.json,重读;挂着的钩子在下一轮开头按新表换
    func save(hooks config: HookConfig) async -> Result<Void, ConfigFileSaveError> {
        await performing { [hookSource] in
            let written = await Task.detached { hookSource.save(config) }.value
            switch written {
            case .success(let load): self.hooks = load
            case .failure(let error): return .failure(error)
            }
            return .success(())
        }
    }

    /// 保存一个 agent 的配置文件,再重新加载一次(干活 Agent 换好,主 Agent 的配置下一轮生效)
    func save(agent id: String, draft: AgentProfileFile.Draft) async -> Result<Void, ConfigFileSaveError> {
        await change { try $0.saveAgent(id: id, draft: draft) }
    }

    func deleteAgentFile(id: String) async -> Result<Void, ConfigFileSaveError> {
        await change { try $0.deleteAgentFile(id: id) }
    }

    func createSkill(name: String) async -> Result<Void, ConfigFileSaveError> {
        await change { try $0.createSkill(name: name) }
    }

    func deleteSkill(_ skill: Skill) async -> Result<Void, ConfigFileSaveError> {
        await change { try $0.deleteSkill(skill) }
    }

    /// 改 agent 配置文件、skill 文件(保存、新建、删除)的同一个收尾:写成了走一次重新加载。
    /// `work` 抛的本该只是 `ConfigFileSaveError`;别的错兜进 `unwritable`,免得丢掉
    private func change(_ work: @escaping @Sendable (AgentConfigStore) throws -> Void)
        async -> Result<Void, ConfigFileSaveError> {
        await performing { [store] in
            let written: Result<Void, ConfigFileSaveError> = await Task.detached { () -> Result<Void, ConfigFileSaveError> in
                do {
                    try work(store)
                    return .success(())
                } catch let failure as ConfigFileSaveError {
                    return .failure(failure)
                } catch {
                    return .failure(.unwritable("\(error.localizedDescription)"))
                }
            }.value
            if case .failure = written { return written }
            await reloadAll()
            return .success(())
        }
    }

    /// 走一次重新加载,再对一遍四份配置
    private func reloadAll() async {
        reloadSummary = await reload()
        await refresh()
    }

    /// 保存进行中标一下(页面的「保存」据此点不了);成了就清掉上一次删除没成的说明
    private func performing(_ work: @MainActor () async -> Result<Void, ConfigFileSaveError>) async -> Result<Void, ConfigFileSaveError> {
        saving = true
        defer { saving = false }
        let result = await work()
        if case .success = result { failures = [] }
        return result
    }

    /// 删除没成:原因留在页面上(删除没有弹窗可放),文件没动
    func report(failure error: ConfigFileSaveError) {
        failures = error.texts
    }
}
