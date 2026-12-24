import StatusSurface
import SwiftUI

/// 模型页(ADR-0041):正在用哪个、有哪些供应商。保存即生效
struct ModelSettingsPage: View {
    let model: ModelSettingsModel
    @AppStorage(ModelPreferences.effortKey) private var effort = ModelPreferences.defaultEffort
    @AppStorage(ModelPreferences.carryReasoningKey) private var carryReasoning = ModelPreferences.defaultCarryReasoning
    @State private var draft: ProviderDraft?
    @State private var removal: ModelProvider?
    @State private var showsAdvanced = false

    private var config: ModelConfig { model.config }

    var body: some View {
        Form {
            if let problem = model.problem {
                Section {
                    Warning(problem)
                    if model.isBroken { Button("另存旧内容,重新配置") { model.discardBroken() } }
                }
            }
            if config.providers.isEmpty {
                Section {
                    Text("还没有模型。添加一个供应商,贴上 key,勾上要用的模型。")
                    addMenu
                }
            } else {
                activeSection
                providerSection
            }
            Section {
                DisclosureGroup("高级", isExpanded: $showsAdvanced) {
                    Toggle("思考回传", isOn: $carryReasoning)
                        .help("每次请求把模型之前的思考带回去,让它接着想;接口不认就关掉")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshKeys() }
        .sheet(item: $draft) { ProviderEditor(settings: model, draft: $0) }
        .confirmationDialog("删除供应商「\(removal?.name ?? "")」?",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) { removal.map { model.delete($0.id) } }
        } message: {
            Text("它的模型会从清单里拿掉;没有别的供应商用同一个 key 时,key 也一起删除。")
        }
    }

    private var activeSection: some View {
        Section {
            Picker("决策模型", selection: decision) {
                if config.decision == nil { Text("未选择").tag(ModelRef?.none) }
                modelChoices(where: { _ in true }) { ModelRef?.some($0) }
            }
            .help("听到指令后拿主意的模型")
            if usesZhipu {
                Picker("思考强度", selection: $effort) {
                    Text("低").tag("low")
                    Text("高").tag("high")
                    Text("最大").tag("max")
                }
                .help("越高想得越久")
            }
            Picker("看图", selection: Binding(get: { model.visionSelection }, set: { model.setVision($0) })) {
                if model.offersSameVision { Text("和决策模型一样").tag(VisionChoice.same) }
                Text("不看图").tag(VisionChoice.off)
                modelChoices(where: \.seesImages) { VisionChoice.model($0) }
            }
            .help("看屏幕截图和图片时用的模型")
            if let notice = model.notice { Warning(notice) }
        } header: {
            Text("正在用")
        }
    }

    private func modelChoices<Tag: Hashable>(where include: @escaping (ModelEntry) -> Bool,
                                             tag: @escaping (ModelRef) -> Tag) -> some View {
        ForEach(config.providers) { provider in
            let models = provider.models.filter(include)
            if !models.isEmpty {
                Section(provider.name) {
                    ForEach(models) { entry in
                        Text(entry.id).tag(tag(ModelRef(provider: provider.id, model: entry.id)))
                    }
                }
            }
        }
    }

    private var providerSection: some View {
        Section {
            ForEach(config.providers) { provider in
                SettingsRow(title: provider.name, detail: Self.host(provider), note: "\(provider.models.count) 个模型",
                            edit: { edit(provider) }, remove: { removal = provider }) {
                    if !model.hasKey(for: provider) {
                        Label {
                            Text("缺 key").foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(SurfaceColors.orange)
                        }
                        .font(DesignTokens.Typography.label)
                        .help("点「编辑」填上 key,否则它的模型用不了")
                    }
                }
            }
            addMenu
        } header: {
            Text("供应商")
        }
    }

    /// 左对齐、带加号的强调色文字:和同一块的行对齐,一眼看得出能点
    /// (表单里的菜单不画按钮底色,`.bordered` 看着像停用了,离屏出图看过)
    private var addMenu: some View {
        HStack {
            Menu {
                ForEach(ProviderTemplate.all) { template in
                    Button(template.name) { draft = ProviderDraft(template: template, keys: model.keys) }
                }
            } label: {
                Label("添加供应商…", systemImage: "plus")
                    .font(DesignTokens.Typography.bodyStrong)
                    .foregroundStyle(.tint)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.isBroken)
            Spacer(minLength: 0)
        }
    }

    private func edit(_ provider: ModelProvider) {
        let template = provider.endpoint.flatMap(ProviderTemplate.matching) ?? .custom
        draft = ProviderDraft(template: template, existing: provider, keys: model.keys)
    }

    private var decision: Binding<ModelRef?> {
        Binding(get: { config.decision }, set: { if let ref = $0 { model.setDecision(ref) } })
    }

    private var chosen: (provider: ModelProvider, model: ModelEntry)? { config.decision.flatMap(config.entry) }
    private var usesZhipu: Bool { chosen?.provider.endpoint?.isGLM == true }

    private static func host(_ provider: ModelProvider) -> String {
        provider.endpoint.flatMap { URL(string: $0.origin)?.host() } ?? provider.address
    }

    /// 解析一项数字输入:范围内的整数才算数;空白、带别的字符、超范围都返回 nil
    static func parse(_ text: String, in range: ClosedRange<Int>) -> Int? {
        guard let number = Int(text.trimmingCharacters(in: .whitespaces)), range.contains(number) else { return nil }
        return number
    }
}
