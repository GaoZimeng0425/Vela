import MCPServer
import Session
import StatusSurface
import SwiftUI

/// 「Agent 配置」页(ADR-0038):agent 的配置文件、skill、MCP server 的定义、钩子规则都在这里增删改。
/// 填完点保存才写文件(整份校验,不过不写),保存后立刻生效;文件仍可手改,打开这一页时重读
struct AgentConfigSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        AgentConfigForm(model: env.agentConfigSettings)
    }
}

/// 表单本体:单独一个视图,直接观察 AgentConfigSettingsModel(它的变化不经过 AppEnvironment)
struct AgentConfigForm: View {
    @ObservedObject var model: AgentConfigSettingsModel

    /// 正在编辑的弹窗
    private enum Editor: Identifiable {
        /// nil = 添加
        case agent(String?)
        case skill
        case server(MCPServerConfig?)
        case rule(HookRule?)

        var id: String {
            switch self {
            case .agent(let id): "agent-\(id ?? "new")"
            case .skill: "skill-new"
            case .server(let server): "server-\(server?.name ?? "new")"
            case .rule(let rule): "rule-\(rule?.identity ?? "new")"
            }
        }
    }

    /// 等用户确认的删除:只记是哪一条。删掉之后的那份等确认时按当时的配置现算——弹窗开着的时候文件可能被手改
    private enum Removal: Identifiable {
        case agent(String)
        case skill(Skill)
        case server(String)
        case rule(HookRule)

        var id: String {
            switch self {
            case .agent(let id): "agent-\(id)"
            case .skill(let skill): "skill-\(skill.name)"
            case .server(let name): "server-\(name)"
            case .rule(let rule): "rule-\(rule.identity)"
            }
        }
    }

    @State private var editor: Editor?
    @State private var removal: Removal?

    /// 主 Agent 在最前,干活 Agent 按名字排
    private var profiles: [AgentProfile] { [model.agents.main] + model.agents.profiles }

    var body: some View {
        Form {
            Section {
                ForEach(profiles, id: \.id) { profile in
                    AgentRow(profile: profile, hasFile: model.agentFiles.contains(profile.id),
                             open: { Reveal.open(model.store.agentFileURL(id: profile.id)) },
                             edit: { editor = .agent(profile.id) },
                             remove: { removal = .agent(profile.id) })
                        .disabled(model.saving)
                }
                Button("添加 Agent…") { editor = .agent(nil) }
                    .disabled(model.saving)
            } header: {
                Text("Agent")
            } footer: {
                Text("一个 agent 一个文件,放在 ~/.vela/agents。与内建的同名就覆盖它:文件里只写在这里改过的项,其余沿用内建。")
            }
            problems(model.agents.problems, titled: "agents 目录里有文件没采用",
                     note: "这些文件没采用:覆盖内建的用回内建的,新定义的不出现。改好文件后点下面的「重新加载」。") {
                Button("Finder 里显示 agents 目录") { Reveal.showInFinder(model.store.agentsDirectory) }
            }

            Section {
                ForEach(model.skills.skills) { skill in
                    SkillRow(skill: skill,
                             open: { Reveal.open(skill.file) },
                             show: { Reveal.showInFinder(skill.file) },
                             remove: { removal = .skill(skill) })
                        .disabled(model.saving)
                }
                if model.skills.skills.isEmpty {
                    Text(model.skills.directoryExists
                        ? "还没有 skill。添加后,agent 就能在自己的配置里引用它。"
                        : "还没有 skill:~/.vela/skills 目录还不存在,添加第一个时会建。")
                        .foregroundStyle(.secondary)
                }
                Button("添加 skill…") { editor = .skill }
                    .disabled(model.saving)
            } header: {
                Text("skill")
            } footer: {
                Text("一份 markdown 指令文档,放在 ~/.vela/skills:开头写名字与一句说明,正文是要照做的做法。"
                    + "正文在自己的编辑器里改,改完点「重新加载」。")
            }
            problems(model.skillProblems, titled: "有 skill 没加载成", note: "改好文件后点下面的「重新加载」。")

            Section {
                ForEach(model.mcp.config.servers, id: \.name) { server in
                    MCPServerRow(server: server, logins: model.logins,
                                 edit: { editor = .server(server) },
                                 remove: { removal = .server(server.name) })
                        .disabled(model.saving)
                }
                if model.mcp.config.servers.isEmpty {
                    Text("还没有 MCP server。添加后,agent 能挂上它的工具,钩子规则也能调它。")
                        .foregroundStyle(.secondary)
                }
                Button("添加 MCP server…") { editor = .server(nil) }
                    .disabled(model.saving)
                PlaintextSecretsRow(file: "mcp.json", count: model.plaintextSecretCount, isSaving: model.saving) {
                    Task { await model.storeSecrets() }
                }
            } header: {
                Text("MCP server")
            } footer: {
                Text("定义在 ~/.vela/mcp.json。本地的由 Vela 拉起进程,远程的是一个 HTTP 地址;"
                    + "在这里填的、认得出是密钥的存进钥匙串,文件里只留记号;认不出的仍写在文件里。")
            }
            problems(model.mcpProblems, titled: "mcp.json 没有采用",
                     note: "上面显示的是上一份有效的定义;在这里保存会覆盖这个文件。")

            Section {
                ForEach(model.hooks.config.rules, id: \.identity) { rule in
                    HookRuleRow(rule: rule,
                                edit: { editor = .rule(rule) },
                                remove: { removal = .rule(rule) })
                        .disabled(model.saving)
                }
                if model.hooks.config.rules.isEmpty {
                    Text("还没有钩子规则。添加后,循环走到那个时刻时,调一个 MCP 工具或跑一条命令。")
                        .foregroundStyle(.secondary)
                }
                Button("添加钩子规则…") { editor = .rule(nil) }
                    .disabled(model.saving)
            } header: {
                Text("钩子规则")
            } footer: {
                Text("定义在 ~/.vela/hooks.json。主 Agent 下一轮开头、干活 Agent 下一件任务开工时按新表挂上。")
            }
            problems(model.hookProblems, titled: "hooks.json 没有采用",
                     note: "上面显示的是上一份有效的规则;在这里保存会覆盖这个文件。")

            if !model.failures.isEmpty {
                Section {
                    ForEach(Array(model.failures.enumerated()), id: \.offset) { _, failure in
                        Text(failure)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.red)
                    }
                } header: {
                    Text("没有改成")
                } footer: {
                    Text("文件没有动。")
                }
            }

            Section {
                HStack(alignment: .firstTextBaseline) {
                    Button("重新加载") { Task { await model.reloadNow() } }
                        .disabled(model.saving)
                    if let summary = model.reloadSummary {
                        Text(summary)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                    }
                }
            } footer: {
                Text("在界面上保存后立刻生效。文件也都可以手改:改了 agent 的配置或 skill 之后点「重新加载」,"
                    + "与对话窗口里的 /reload 相同。")
            }
        }
        .formStyle(.grouped)
        .onAppear { Task { await model.refresh() } }
        .sheet(item: $editor) { editor in
            switch editor {
            case .agent(let id): AgentProfileEditor(model: model, id: id)
            case .skill: NewSkillEditor(model: model)
            case .server(let server): MCPServerEditor(model: model, existing: server)
            case .rule(let rule): HookRuleEditor(model: model, existing: rule)
            }
        }
        .confirmationDialog(removal.map { Self.confirmation($0, model: model).title } ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) { remove() }
        } message: {
            Text(removal.map { Self.confirmation($0, model: model).message } ?? "")
        }
    }

    /// 文件在、但没采用的那些问题
    @ViewBuilder
    private func problems<Extra: View>(_ list: [String], titled title: String, note: String,
                                       @ViewBuilder extra: () -> Extra = { EmptyView() }) -> some View {
        if !list.isEmpty {
            Section {
                ForEach(Array(list.enumerated()), id: \.offset) { _, problem in
                    Text(problem)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.red)
                }
                extra()
            } header: {
                Text(title)
            } footer: {
                Text(note)
            }
        }
    }

    /// 删除前说清删的是什么、谁还在用它
    private static func confirmation(_ removal: Removal, model: AgentConfigSettingsModel) -> (title: String, message: String) {
        let profiles = [model.agents.main] + model.agents.profiles
        switch removal {
        case .agent(let id):
            let builtin = id == AgentProfile.mainID || AgentProfile.builtinWorkers.contains { $0.id == id }
            let gone = builtin ? "删掉后回到内建的 \(id)。" : "删掉后就没有「\(id)」这种干活 Agent 了。"
                + "routes.json 里若写着它,删掉后路由表沿用上一份,重新加载的摘要里会说。"
            return ("删除 \(id).json?", gone)
        case .skill(let skill):
            let users = profiles.filter { $0.skillNames.contains(skill.name) }.map(\.id)
            return ("删除 skill「\(skill.name)」?", "文件移进废纸篓。" + referenced(users, by: "Agent"))
        case .server(let name):
            let users = profiles.filter { $0.mcpServers.contains(name) }.map(\.id)
            let rules = model.hooks.config.rules.filter { $0.server == name }
            return ("删除 MCP server「\(name)」?", "从 mcp.json 里去掉。" + referenced(users, by: "Agent")
                + referenced(rules.map(\.hookName), by: "钩子规则"))
        case .rule(let rule):
            return ("删除钩子规则「\(rule.hookName)」?", "它挂在\(HookEventLabel.menuTitle(rule.event))上。")
        }
    }

    /// 还在用它的那些:「还被这些 X 引用,删掉后它们找不到它:a、b。」;没有就不说
    private static func referenced(_ names: [String], by kind: String) -> String {
        names.isEmpty ? "" : "还被这些\(kind)引用,删掉后它们找不到它:\(names.joined(separator: "、"))。"
    }

    /// 按此刻的配置算,不按按下「删除」那一刻的
    private func remove() {
        guard let removal else { return }
        self.removal = nil
        Task {
            let result: Result<Void, ConfigFileSaveError>
            switch removal {
            case .agent(let id):
                result = await model.deleteAgentFile(id: id)
            case .skill(let skill):
                result = await model.deleteSkill(skill)
            case .server(let name):
                var config = model.mcp.config
                config.servers.removeAll { $0.name == name }
                result = await model.save(mcp: config)
            case .rule(let rule):
                var config = model.hooks.config
                config.rules.removeAll { $0.identity == rule.identity }
                result = await model.save(hooks: config)
            }
            if case .failure(let error) = result { model.report(failure: error) }
        }
    }
}
