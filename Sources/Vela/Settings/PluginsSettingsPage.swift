import StatusSurface
import SwiftUI

/// 「插件」页(ADR-0045 第 9 条):一个仓库一节,一个插件一行
struct PluginsSettingsPage: View {
    @ObservedObject var model: PluginSettingsModel
    @ObservedObject var agentConfig: AgentConfigSettingsModel

    var body: some View {
        PluginsSettingsForm(model: model, agents: agents)
            .task { await model.watch() }
    }

    private var agents: [PluginAgentChoice] {
        ([agentConfig.agents.main] + agentConfig.agents.profiles.filter { $0.external == nil }).map { PluginAgentChoice(id: $0.id) }
    }
}

struct PluginsSettingsForm: View {
    @ObservedObject var model: PluginSettingsModel
    let agents: [PluginAgentChoice]

    private enum Sheet: Identifiable {
        case add
        /// `enables`:拨开关时弹出来的
        case plugin(PluginInfo, enables: Bool)

        var id: String {
            switch self {
            case .add: "add"
            case .plugin(let plugin, _): "plugin-\(plugin.id)"
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var removal: PluginRepositoryInfo?

    var body: some View {
        Form {
            if !model.isLoaded {
                Section {
                    Skeleton(label: "正在读插件") { SkeletonLines(trailing: [0, 40, 160]) }
                }
            } else if model.repositories.isEmpty {
                Section {
                    Text("还没有插件。插件是别人写好的服务:它能主动报事给 Vela,例如 Slack 来了新消息;"
                        + "agent 也能让它做事,例如回一条。点「添加仓库…」,填一个 GitHub 仓库或本机文件夹。")
                        .foregroundStyle(SurfaceColors.secondaryText)
                }
            }
            ForEach(model.repositories) { repository in
                PluginRepositorySection(model: model, repository: repository,
                                        open: { sheet = .plugin($0, enables: $1) }, remove: { removal = repository })
            }
            Section {
                Button("添加仓库…") { sheet = .add }
            } footer: {
                SectionFooter("插件以你的身份在这台 Mac 上运行。关掉就停,Vela 重启后会把开着的再打开。")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .add: AddRepositoryDialog(model: model)
            case .plugin(let plugin, let enables):
                PluginDialog(model: model, plugin: plugin, agents: choices(for: plugin), enables: enables)
            }
        }
        .confirmationDialog(removal.map { "移除「\($0.title)」?" } ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { repository in
            Button("移除", role: .destructive) { Task { await model.remove(repository.id) } }
        } message: { repository in
            Text(PluginChangeText.removal(repository, agentTitle: PluginAgentChoice.title(of:)))
        }
    }

    /// 插件记着、但配置里已经没有的 agent 也列出来,能取消勾选
    private func choices(for plugin: PluginInfo) -> [PluginAgentChoice] {
        let known = Set(agents.map(\.id))
        return agents + plugin.agents.filter { !known.contains($0) }.map { PluginAgentChoice(id: $0) }
    }
}

/// 一个仓库一节
struct PluginRepositorySection: View {
    @ObservedObject var model: PluginSettingsModel
    let repository: PluginRepositoryInfo
    /// 第二个值:是不是拨开关带出来的
    let open: (PluginInfo, Bool) -> Void
    let remove: () -> Void

    private var isBusy: Bool { model.busy[repository.id] != nil }
    /// 开关命令排在移除后面,回来只会报「没有装」;移除没成时排着的「打开」还会把它又开起来
    private var isRemoving: Bool { model.busy[repository.id] == .removing }
    private var isFolder: Bool {
        if case .folder = repository.id { true } else { false }
    }

    /// 合集仓库里常有一大批只带命令、子代理的:收起来
    private var setAside: [PluginInfo] { repository.plugins.filter(\.isSetAside) }

    static func setAsideTitle(_ aside: Int, of total: Int) -> String {
        guard aside == total else { return "另有 \(aside) 个 Vela 用不了" }
        return total == 1 ? "这个插件 Vela 用不了" : "\(aside) 个插件 Vela 都用不了"
    }

    private func row(_ plugin: PluginInfo) -> some View {
        PluginRow(plugin: plugin, isOn: model.isOn(plugin), isSwitching: model.switching[plugin.id] != nil,
                  failure: model.rowErrors[plugin.id], isRemoving: isRemoving, open: { open(plugin, false) }) { enabled in
            // 没认可过命令、或还差参数:不直接开,先给他看弹窗
            if enabled, plugin.needsDialogToEnable {
                open(plugin, true)
            } else {
                Task { await model.setEnabled(enabled, plugin: plugin.id) }
            }
        }
    }

    private var subtitle: String {
        if case .folder(let path) = repository.id { return path }
        return repository.commit.map { "提交 \($0.prefix(7))" } ?? ""
    }

    var body: some View {
        Section {
            ForEach(repository.plugins.filter { !$0.isSetAside }) { row($0) }
            if !setAside.isEmpty {
                DisclosureGroup(Self.setAsideTitle(setAside.count, of: repository.plugins.count)) {
                    ForEach(setAside) { row($0) }
                }
                .foregroundStyle(SurfaceColors.secondaryText)
            }
            ForEach(model.notes[repository.id] ?? [], id: \.self) { PluginNoteRow(note: $0) }
            HStack(spacing: DesignTokens.Spacing.sm) {
                Spacer()
                if isBusy { ProgressView().controlSize(.small) }
                Button(isFolder ? "重新读取" : "更新") { Task { await model.update(repository.id) } }
                    .accessibilityLabel("\(isFolder ? "重新读取" : "更新")「\(repository.title)」")
                Button("移除…", role: .destructive, action: remove)
                    .accessibilityLabel("移除「\(repository.title)」")
            }
            .controlSize(.small)
            .disabled(isBusy)
        } header: {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(repository.title)
                Text(subtitle)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .textSelection(.enabled)
            }
        }
    }
}

/// 一个插件一行:名字、一句状态、「设置…」、小号开关
struct PluginRow: View {
    let plugin: PluginInfo
    let isOn: Bool
    let isSwitching: Bool
    let failure: String?
    /// 所在仓库正在移除:开关与「设置…」都停用
    var isRemoving = false
    let open: () -> Void
    let toggle: (Bool) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(plugin.title)
                switch PluginStatusText.pace(of: plugin, now: Date()) {
                case .still: status(PluginStatusText.of(plugin, now: Date()))
                case .once(let date): status(on: .explicit([Date(), date]))
                case .everySecond: status(on: .periodic(from: .now, by: 1))
                }
                if let failure { Warning(failure) }
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            Button("设置…", action: open)
                .controlSize(.small)
                .accessibilityLabel("设置「\(plugin.title)」")
                .disabled(isRemoving)
            Toggle("打开「\(plugin.title)」", isOn: Binding(get: { isOn }, set: toggle))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(Self.locksToggle(plugin, isOn: isOn, isSwitching: isSwitching, isRemoving: isRemoving))
        }
    }

    /// 出了问题的只挡「开」:开着的要关得掉
    static func locksToggle(_ plugin: PluginInfo, isOn: Bool, isSwitching: Bool, isRemoving: Bool = false) -> Bool {
        isRemoving || isSwitching || (!isOn && plugin.problem != nil)
    }

    private func status(on schedule: some TimelineSchedule) -> some View {
        TimelineView(schedule) { context in status(PluginStatusText.of(plugin, now: context.date)) }
    }

    @ViewBuilder private func status(_ status: PluginStatusText) -> some View {
        switch status.tone {
        case .quiet: Caption(status.text)
        case .good: StatusCaption(status.text, symbol: "checkmark.circle.fill", tint: SurfaceColors.green)
        case .attention: StatusCaption(status.text, symbol: "exclamationmark.circle.fill", tint: SurfaceColors.orange)
        case .bad: Warning(status.text)
        }
    }
}

/// 仓库底下、加完仓库之后的一行话
struct PluginNoteRow: View {
    let note: PluginNote

    var body: some View {
        if note.isFailure {
            Warning(note.text)
        } else if note.names.isEmpty {
            Caption(note.text).textSelection(.enabled)
        } else {
            DisclosureGroup {
                Caption(note.names.joined(separator: "、")).textSelection(.enabled)
            } label: {
                Caption(note.text)
            }
        }
    }
}
