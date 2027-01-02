import Session
import StatusSurface
import SwiftUI

/// 添加或编辑一个 agent 的弹窗里的草稿:显示的是这一种 agent 现在生效的各项
struct AgentProfileDraft: Equatable {
    enum Tools: String, CaseIterable {
        /// 只有主 Agent 有:文件里不写,沿用代码里的
        case inherit = "沿用内建"
        case all = "全部执行工具"
        case only = "只留这几个"
    }

    var id: String
    var summary = ""
    var systemPrompt = ""
    var tools: Tools
    /// 一行一个
    var toolNames = ""
    var skills: Set<String> = []
    var servers: Set<String> = []
    /// 表单里还没有勾选插件的地方:原样带着,保存时不丢
    var plugins: [String] = []
    var observesScreen = ScreenObservation.everyStep
    var usesScreen = true
    var maxConcurrent = "1"
    /// 空 = 沿用全局
    var model = ""
    var effort = ""

    /// `profile` 是这一种 agent 现在生效的(添加时是 nil);`base` 是代码里那一份(只有主 Agent 与外部 agent 有)
    init(id: String, profile: AgentProfile?, base: AgentProfile?) {
        self.id = id
        if let names = profile?.toolNames {
            tools = .only
            toolNames = names.sorted().joined(separator: "\n")
        } else {
            tools = base == nil ? .all : .inherit
        }
        summary = profile?.summary ?? ""
        systemPrompt = profile?.systemPrompt ?? ""
        skills = Set(profile?.skillNames ?? [])
        servers = Set(profile?.mcpServers ?? [])
        plugins = profile?.plugins ?? []
        observesScreen = profile?.observesScreen ?? .everyStep
        usesScreen = profile?.usesScreen ?? true
        maxConcurrent = String(profile?.maxConcurrent ?? 1)
        model = profile?.model ?? ""
        effort = profile?.effort ?? ""
    }

    /// 代码里没有那一份的没有「沿用内建」
    static func toolChoices(hasBuiltin: Bool) -> [Tools] { hasBuiltin ? Tools.allCases : [.all, .only] }

    /// 文件里要写的(`AgentProfileFile.Draft(form:)`):完整定义;有 `base` 的只留与它不同的,工具选「沿用内建」的不写。
    /// 选了的 skill、server 按清单的顺序排,清单里没有的排在后面
    func fileDraft(skillCatalog: [String], serverCatalog: [String], base: AgentProfile?) -> AgentProfileFile.Draft {
        let written: AgentProfileFile.Draft.Tools?
        switch tools {
        case .inherit: written = nil
        case .all: written = .all
        case .only: written = .only(Set(SettingsText.names(toolNames)))
        }
        return AgentProfileFile.Draft(
            form: summary, systemPrompt: systemPrompt, tools: written,
            skills: Self.ordered(skills, catalog: skillCatalog), mcp: Self.ordered(servers, catalog: serverCatalog),
            plugins: plugins,
            observesScreen: observesScreen, usesScreen: usesScreen, maxConcurrent: Int(maxConcurrent) ?? 1,
            model: model.isEmpty ? nil : model, effort: effort.isEmpty ? nil : effort, base: base)
    }

    /// 写不成结构的地方:读的那一套查不到(根本写不进文件),只能在这里查
    var localProblems: [String] {
        let count = maxConcurrent.trimmingCharacters(in: .whitespaces)
        return count.isEmpty || Int(count) != nil ? [] : ["同时最多跑几件要是整数"]
    }

    private static func ordered(_ chosen: Set<String>, catalog: [String]) -> [String] {
        catalog.filter(chosen.contains) + chosen.subtracting(catalog).sorted()
    }
}

/// 添加或编辑一个 agent 的配置(主 Agent 的也是它:一次只跑一轮,「同时最多跑」不出现)
struct AgentProfileEditor: View {
    @ObservedObject var model: AgentConfigSettingsModel
    @State private var draft: AgentProfileDraft
    /// 保存被拦下时的问题;格子一改就清掉
    @State private var failure: [String] = []
    @Environment(\.dismiss) private var dismiss
    /// 添加时是 nil
    private let existingID: String?
    /// 代码里那一份(主 Agent、外部 agent);别的是 nil
    private let base: AgentProfile?

    init(model: AgentConfigSettingsModel, id: String?) {
        self.model = model
        existingID = id
        let lookup = id ?? ""
        let isMain = lookup == AgentProfile.mainID
        base = isMain ? AgentProfile.main : AgentProfile.externalWorkers.first { $0.id == lookup }
        let profile = isMain ? model.agents.main : model.agents.profiles.first { $0.id == lookup }
        _draft = State(initialValue: AgentProfileDraft(id: lookup, profile: id == nil ? nil : profile, base: base))
    }

    private var isMain: Bool { base?.id == AgentProfile.mainID }
    /// 能引用的:skills 目录里读得出的
    private var skillCatalog: [String] { model.skills.skills.map(\.name) }

    private var serverCatalog: [String] { model.mcp.config.servers.map(\.name) }
    private var id: String { draft.id.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var written: AgentProfileFile.Draft {
        draft.fileDraft(skillCatalog: skillCatalog, serverCatalog: serverCatalog, base: base)
    }

    private var problems: [String] {
        draft.localProblems + (existingID == nil ? model.newAgentProblems(id: id) : [])
            + AgentProfileStore.fileProblems(id: id, draft: written) + failure
    }

    var body: some View {
        EditorFrame(title: existingID == nil ? "添加 Agent" : "编辑 \(id)", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            Hinted(hint: "小写字母、数字、- 或 _,以字母或数字开头。添加后不能改:它是任务类型,路由表和别的配置都认它。") {
                TextField("名字", text: $draft.id)
                    .disabled(existingID != nil)
                    .autocorrectionDisabled()
            }
            LongField(name: "说明", text: $draft.summary, lines: 1...3, hint: "一句话说明这种活管什么,不超过 200 字;主 Agent 据此挑类型。")
            if base?.external == nil { ownFields }
            if !isMain {
                Hinted(hint: "这种活同时最多跑几件,1–8。") {
                    ShortField(name: "同时最多跑", text: $draft.maxConcurrent)
                }
            }
        }
        .onChange(of: draft) { _, _ in failure = [] }
    }

    /// Vela 自己的循环才用得上的:外部 agent 有它自己的模型、工具与设置
    @ViewBuilder private var ownFields: some View {
        LongField(name: "系统提示词", text: $draft.systemPrompt, lines: 6...18, hint: "整份系统提示词。")
        Picker("工具", selection: $draft.tools) {
            ForEach(toolChoices, id: \.self) { choice in
                Text(choice.rawValue).tag(choice)
            }
        }
        if draft.tools == .only {
            LongField(name: "工具名", text: $draft.toolNames, lines: 1...8, monospaced: true,
                      hint: "一行一个。MCP 的工具写成 mcp__<server>__<工具名>,或 mcp__<server>__* 表示这个 server 的全部工具。")
        }
        AgentModelPickers(config: model.modelConfig(), model: $draft.model, effort: $draft.effort)
        Hinted(hint: "开工时把 skill 的正文接在它的系统提示词后面。") {
            LabeledContent("skill") {
                toggles(catalog: skillCatalog, chosen: draft.skills, toggle: skillToggle)
            }
        }
        Hinted(hint: "挂上的 MCP 工具进它的工具目录;每件任务里第一次用都要放行。") {
            LabeledContent("MCP server") {
                toggles(catalog: serverCatalog, chosen: draft.servers, toggle: serverToggle)
            }
        }
        Hinted(hint: "发请求前采不采屏幕观察。按需:第一次用到屏幕(点击、打字、看屏等)之后的步才看。") {
            Picker("看屏幕", selection: $draft.observesScreen) {
                Text("每一步").tag(ScreenObservation.everyStep)
                Text("按需").tag(ScreenObservation.onDemand)
                Text("不看").tag(ScreenObservation.never)
            }
        }
        Hinted(hint: "开着:开工就占住屏幕,别的会动屏幕的活排队;关着:第一次动屏幕时才占。屏幕全机同一时刻只归一个 agent。") {
            Toggle("开工就占屏幕", isOn: $draft.usesScreen)
        }
    }

    private var toolChoices: [AgentProfileDraft.Tools] { AgentProfileDraft.toolChoices(hasBuiltin: base != nil) }

    /// 选了的一组名字:清单里有的按清单的顺序,选了但清单里没有的排在后面、标出来
    private func toggles(catalog: [String], chosen: Set<String>, toggle: @escaping (String) -> Binding<Bool>) -> some View {
        let missing = chosen.subtracting(catalog).sorted()
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            if catalog.isEmpty && missing.isEmpty {
                Text("还没有")
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
            ForEach(catalog, id: \.self) { name in
                Toggle(name, isOn: toggle(name))
            }
            ForEach(missing, id: \.self) { name in
                Toggle("\(name)(清单里没有)", isOn: toggle(name))
            }
        }
    }

    private func skillToggle(_ name: String) -> Binding<Bool> {
        Binding(get: { draft.skills.contains(name) },
                set: { if $0 { draft.skills.insert(name) } else { draft.skills.remove(name) } })
    }

    private func serverToggle(_ name: String) -> Binding<Bool> {
        Binding(get: { draft.servers.contains(name) },
                set: { if $0 { draft.servers.insert(name) } else { draft.servers.remove(name) } })
    }

    private func save() async {
        switch await model.save(agent: id, draft: written) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}

/// 新建一个 skill:只问名字。文件带 front-matter 的骨架,正文是占位的话,在自己的编辑器里改
struct NewSkillEditor: View {
    @ObservedObject var model: AgentConfigSettingsModel
    @State private var name = ""
    @State private var failure: [String] = []
    @Environment(\.dismiss) private var dismiss

    private var problems: [String] {
        model.newSkillProblems(name: name.trimmingCharacters(in: .whitespacesAndNewlines)) + failure
    }

    var body: some View {
        EditorFrame(title: "添加 skill", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            Hinted(hint: "就是文件名。小写字母、数字或连字符;agent 在自己的配置里按它引用。") {
                TextField("名字", text: $name)
                    .autocorrectionDisabled()
            }
            Text("建出来的是 ~/.vela/skills/<名字>.md,开头两行说明什么时候用它,正文写要照做的做法。")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(SurfaceColors.secondaryText)
        }
        .onChange(of: name) { _, _ in failure = [] }
    }

    private func save() async {
        switch await model.createSkill(name: name) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}
