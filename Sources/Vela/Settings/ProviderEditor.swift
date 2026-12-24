import StatusSurface
import SwiftUI

/// 添加 / 编辑供应商(ADR-0041):地址与 key,获取模型,勾上要用的
struct ProviderEditor: View {
    let settings: ModelSettingsModel
    @Bindable var draft: ProviderDraft
    @Environment(\.dismiss) private var dismiss
    @State private var saveProblem: String?
    @State private var showsManual = false
    @FocusState private var addressFocused: Bool

    /// 清单很长时只画前面这些,其余靠搜索
    private static let shownLimit = 100

    var body: some View {
        EditorFrame(title: draft.isNew ? "添加供应商" : "编辑供应商", isSaving: false, problems: [],
                    cancel: { dismiss() }, save: save, sectioned: true, nextStep: draft.nextStep) {
            connectionSection
            modelSection
        }
        .frame(width: 540, height: 640)
        .onChange(of: addressFocused) { _, focused in
            if !focused { draft.commitAddress() }
        }
        .onChange(of: draft.fetchFailure) { _, failure in
            if failure != nil { showsManual = true }
        }
        .onAppear { showsManual = draft.fetchFailure != nil }
        .onDisappear { draft.cancel() }
    }

    private var connectionSection: some View {
        Section {
            TextField("名称", text: $draft.name, prompt: Text("怎么称呼它"))
            TextField("接口地址", text: $draft.address, prompt: Text("https://…/v1"))
                .focused($addressFocused)
                .onSubmit { draft.commitAddress() }
            if let problem = draft.addressProblem { Warning(problem) }
            HStack(spacing: DesignTokens.Spacing.sm) {
                SecureField("API key", text: $draft.key,
                            prompt: Text(draft.hasStoredKey ? "已保存,留空就不改" : draft.needsKey ? "在这里粘贴" : "本机服务可以不填"))
                if let page = draft.keyPage { Link("获取 key", destination: page) }
            }
            if let notice = draft.notice { Warning(notice) }
            HStack(spacing: DesignTokens.Spacing.sm) {
                fetchButton
                switch draft.fetchState {
                case .idle: EmptyView()
                case .loading: ProgressView().controlSize(.small)
                case .done(let count): Caption("拿到 \(count) 个")
                case .failed(let why): Warning(why)
                }
            }
            if let saveProblem { Warning(saveProblem) }
        }
    }

    /// 有 key 还没清单时它就是下一步,用突出样式
    @ViewBuilder private var fetchButton: some View {
        let button = Button("获取模型") { draft.startFetch() }.disabled(draft.fetchState == .loading)
        if draft.isReadyToFetch && draft.models.isEmpty {
            button.buttonStyle(.borderedProminent)
        } else {
            button
        }
    }

    private var modelSection: some View {
        let visible = draft.visibleModels
        return Section("模型") {
            if draft.models.count > 8 {
                TextField("搜索", text: $draft.search, prompt: Text("按名字筛"))
            }
            ForEach(visible.prefix(Self.shownLimit)) { entry in
                ModelChoiceRow(draft: draft, entry: entry)
            }
            if visible.count > Self.shownLimit {
                Caption("还有 \(visible.count - Self.shownLimit) 个,用搜索缩小范围")
            }
            DisclosureGroup("手动添加模型名", isExpanded: $showsManual) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    TextField("模型名", text: $draft.manualName, prompt: Text("照接口文档写"))
                        .onSubmit { draft.addManual() }
                    Button("添加") { draft.addManual() }
                        .disabled(draft.manualName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .foregroundStyle(SurfaceColors.secondaryText)
        }
    }

    private func save() {
        guard let (provider, key) = draft.prepareSave() else { return }
        do {
            try settings.save(provider, key: key)
            dismiss()
        } catch {
            saveProblem = (error as? ModelConfigError)?.errorDescription ?? ModelKeyError.describe(error)
        }
    }
}

/// 清单里的一个模型;勾上后露出能看图、测试和两个数
struct ModelChoiceRow: View {
    let draft: ProviderDraft
    let entry: ModelEntry
    @State private var showsLimits = false

    var body: some View {
        let checked = draft.checked.contains(entry.id)
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Toggle(entry.id, isOn: Binding(get: { checked }, set: { draft.setChecked(entry.id, $0) }))
                    .toggleStyle(.checkbox)
                Spacer(minLength: DesignTokens.Spacing.sm)
                if checked {
                    Toggle("能看图", isOn: binding(\.seesImages)).toggleStyle(.checkbox)
                    Button("测试") { draft.startTest(entry.id) }
                        .disabled(draft.tests[entry.id] == .running)
                    DisclosureButton { showsLimits.toggle() } label: {
                        DisclosureChevron(open: showsLimits)
                            .frame(width: ActivityMetrics.minHitHeight, height: ActivityMetrics.minHitHeight) // 光箭头太小,点不准
                            .contentShape(Rectangle())
                            .modifier(HoverBrightenedText())
                    }
                    .help("上下文窗口与单次输出上限")
                    .accessibilityLabel("上下文窗口与单次输出上限,\(showsLimits ? "已展开" : "已收起")")
                }
            }
            .controlSize(.small)
            if checked {
                testResult
                if showsLimits {
                    Group {
                        NumberField(title: "上下文窗口", value: binding(\.contextWindow),
                                    range: ModelPreferences.contextWindowRange, help: "单位 token;用到 80% 时自动压缩对话")
                        NumberField(title: "单次输出上限", value: binding(\.maxOutputTokens),
                                    range: ModelPreferences.maxOutputTokensRange, help: "单位 token;超过模型本身的上限,接口会拒绝")
                    }
                    .transition(.opacity)
                }
            }
        }
    }

    @ViewBuilder private var testResult: some View {
        switch draft.tests[entry.id] {
        case nil: EmptyView()
        case .running: Caption("正在测…")
        case .passed(let seconds):
            StatusCaption(String(format: "通了,%.1f 秒", seconds), symbol: "checkmark.circle.fill", tint: SurfaceColors.green)
        case .failed(let why): Warning(why)
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<ModelEntry, Value>) -> Binding<Value> {
        Binding(get: { entry[keyPath: path] }, set: {
            var changed = entry
            changed[keyPath: path] = $0
            draft.update(changed)
        })
    }
}

/// 一项数字:解析成范围内的整数才写进去
private struct NumberField: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let help: String

    @State private var text = ""

    var body: some View {
        VStack(alignment: .trailing, spacing: DesignTokens.Spacing.xs) {
            LabeledContent(title) {
                TextField("", text: $text)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 120)
            }
            .help(help)
            .onAppear { text = String(value) }
            .onChange(of: text) { _, new in
                if let parsed = ModelSettingsPage.parse(new, in: range) { value = parsed }
            }
            if ModelSettingsPage.parse(text, in: range) == nil {
                Warning("要 \(range.lowerBound) – \(range.upperBound) 之间的整数")
            }
        }
    }
}

/// 一行灰色小字
struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
    }
}

/// 一行小字,前面一个带状态色的图标:颜色只给图标,字用主色(染了色的字在浅色底上读不清)
struct StatusCaption: View {
    let text: String
    let symbol: String
    let tint: Color
    let font: Font

    init(_ text: String, symbol: String, tint: Color, font: Font = DesignTokens.Typography.caption) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
        self.font = font
    }

    var body: some View {
        Label {
            Text(text).foregroundStyle(.primary).textSelection(.enabled)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(font)
    }
}

/// 一行出错说明:红色图标加主色的字
struct Warning: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        StatusCaption(text, symbol: "exclamationmark.triangle.fill", tint: SurfaceColors.red)
    }
}
