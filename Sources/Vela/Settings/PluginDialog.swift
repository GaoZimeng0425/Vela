import AgentCore
import AppKit
import Plugins
import Session
import StatusSurface
import SwiftUI

/// 「给谁用」里的一项
struct PluginAgentChoice: Identifiable, Equatable {
    let id: String

    var title: String { Self.title(of: id) }

    static func title(of id: String) -> String { id == AgentProfile.mainID ? "主 Agent" : id }
}

/// 一个插件的弹窗。没认可过命令(头一次打开、命令变了)时先列出要跑什么,按钮是「打开」;平时是改设置,按钮是「保存」
struct PluginDialog: View {
    @ObservedObject var model: PluginSettingsModel
    /// 打开弹窗那一刻的样子:「打开」认可的就是这里列出来的命令
    let plugin: PluginInfo
    let agents: [PluginAgentChoice]
    /// 是拨开关时弹出来的:存好接着打开
    var enables = false
    @State private var draft: PluginDraft
    @State private var failure: String?
    /// 保存写进去了、后面一步没成时,存完的那一份;权限从它往下比
    @State private var saved: PluginInfo?
    @State private var log: [String] = []
    @Environment(\.dismiss) private var dismiss

    init(model: PluginSettingsModel, plugin: PluginInfo, agents: [PluginAgentChoice], enables: Bool = false) {
        self.model = model
        self.plugin = plugin
        self.agents = agents
        self.enables = enables
        _draft = State(initialValue: PluginDraft(plugin, defaultAgent: AgentProfile.mainID))
    }

    static func confirmTitle(review: PluginReview?, enables: Bool) -> String {
        if review != nil { return "打开" }
        return enables ? "保存并打开" : "保存"
    }

    private var problems: [String] {
        draft.problems(plugin.parameters, stored: plugin.stored, kind: PluginPaths.kind)
            + (model.changedSinceOpened(saved ?? plugin,
                                        loosening: draft.edit(for: plugin, approving: false, since: saved).loosens)
                    ? ["要跑的东西刚变了,关掉重新看一眼"] : [])
    }

    var body: some View {
        EditorFrame(title: plugin.review != nil ? "打开「\(plugin.title)」?" : plugin.title,
                    isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await confirm() } },
                    sectioned: true, nextStep: plugin.problem,
                    confirmTitle: Self.confirmTitle(review: plugin.review, enables: enables),
                    confirmsOnReturn: plugin.review == nil, failure: failure) {
            PluginDialogSections(plugin: plugin, agents: agents, draft: $draft, log: log,
                                 restart: { Task { await restart() } })
        }
        .frame(width: 540, height: 640)
        .onChange(of: draft) { _, _ in failure = nil }
        .task { if plugin.review == nil { log = await model.log(of: plugin.id) } }
    }

    private func confirm() async {
        let edit = draft.edit(for: plugin, approving: plugin.review != nil, since: saved)
        // 带认可的那次保存本来就连着打开
        failure = enables && plugin.review == nil
            ? await model.saveAndEnable(edit, plugin: plugin.id)
            : await model.save(edit, plugin: plugin.id)
        if failure == nil { dismiss() }
        saved = model.lastSaved ?? saved
    }

    private func restart() async {
        await model.restart(plugin.id)
        log = await model.log(of: plugin.id)
    }
}

/// 弹窗里的几节。单独一个视图:界面预览与出图不带弹窗的壳
struct PluginDialogSections: View {
    let plugin: PluginInfo
    let agents: [PluginAgentChoice]
    @Binding var draft: PluginDraft
    let log: [String]
    let restart: () -> Void

    enum Part { case about, command, action, parameter, agent, instruction, log }

    /// 要认可的时候命令排第一:说明是作者写的,放在前面能写一段假的「会一直运行」,再用空行把真的顶出视野
    static func order(reviewing: Bool) -> [Part] {
        reviewing ? [.command, .about, .action, .parameter, .agent]
            : [.about, .parameter, .action, .agent, .instruction, .log]
    }

    var body: some View {
        ForEach(Self.order(reviewing: plugin.review != nil), id: \.self) { section($0) }
    }

    @ViewBuilder private func section(_ part: Part) -> some View {
        switch part {
        case .about: aboutSection
        case .command: commandSection
        case .action: actionSection
        case .parameter: parameterSection
        case .agent: agentSection
        case .instruction: instructionSection
        case .log: logSection
        }
    }

    private var aboutSection: some View {
        Section {
            // 提醒在说明前面,同一个理由
            ForEach(plugin.notes, id: \.self) { Warning($0) }
            Text([plugin.summary, plugin.version ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                .foregroundStyle(SurfaceColors.secondaryText)
        }
    }

    /// 不止一条的写明条数:第一条后面能挂上很长一串,看不出底下还有
    static func commandTitle(_ count: Int) -> String {
        count > 1 ? "会一直运行(共 \(count) 条命令)" : "会一直运行"
    }

    @ViewBuilder private var commandSection: some View {
        if !plugin.commands.isEmpty {
            Section {
                ForEach(Array(plugin.commands.enumerated()), id: \.offset) { _, command in
                    Text(command)
                        .font(DesignTokens.Typography.mono)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(Self.commandTitle(plugin.commands.count))
            } footer: {
                SectionFooter("以你的身份运行,能读你的文件、能上网,也看得到别的插件的密钥。"
                    + "Vela 挡住它改 Vela 的配置、密钥目录和登录启动项,也不让它录音、用摄像头、录屏。")
            }
        }
    }

    @ViewBuilder private var actionSection: some View {
        if !plugin.actions.isEmpty {
            Section("能让它做") {
                ForEach(plugin.actions, id: \.name) { action in
                    PluginActionRow(action: action, permission: permission(of: action))
                }
            }
        }
    }

    private func permission(of action: PluginActionInfo) -> Binding<ActionPermission> {
        Binding(get: { draft.permissions[action.name] ?? action.permission },
                set: { draft.permissions[action.name] = $0 })
    }

    @ViewBuilder private var parameterSection: some View {
        if !plugin.parameters.isEmpty {
            Section {
                ForEach(plugin.parameters, id: \.key) { parameter in
                    PluginParameterField(parameter: parameter, isStored: plugin.stored.contains(parameter.key),
                                         draft: $draft)
                }
            } header: {
                Text("参数")
            } footer: {
                if plugin.review == nil { SectionFooter("改了参数,保存后会自动重启。") }
            }
        }
    }

    private var agentSection: some View {
        Section("给谁用") {
            ForEach(agents) { agent in
                Toggle(agent.title, isOn: membership(agent.id))
                    .toggleStyle(.checkbox)
            }
        }
    }

    private func membership(_ id: String) -> Binding<Bool> {
        Binding(get: { draft.agents.contains(id) },
                set: { if $0 { draft.agents.insert(id) } else { draft.agents.remove(id) } })
    }

    private var instructionSection: some View {
        Section {
            LongField(name: "报来的事怎么处理", text: $draft.reportInstruction,
                      hint: "它报来的内容只当资料看,不会当成指令。")
        }
    }

    private var logSection: some View {
        Section("最近日志") {
            if log.isEmpty {
                Caption("还没有日志。服务打印出来的内容会出现在这里。")
            } else {
                Text(log.joined(separator: "\n"))
                    .font(DesignTokens.Typography.monoCaption)
                    .textSelection(.enabled)
            }
            if plugin.enabled { Button("重启", action: restart) }
        }
    }
}

enum PluginPaths {
    static func kind(_ path: String) -> PluginFileKind? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: (path as NSString).expandingTildeInPath, isDirectory: &isDirectory)
        else { return nil }
        return isDirectory.boolValue ? .directory : .file
    }

    /// 让用户挑一个文件或文件夹;nil = 取消
    @MainActor
    static func pick(directory: Bool) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
