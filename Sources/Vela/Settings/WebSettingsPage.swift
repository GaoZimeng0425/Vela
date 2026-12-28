import StatusSurface
import SwiftUI
import WebAccess

/// 联网页(ADR-0048 第 11 条):搜索与读网页各选一家,下面五家各自填、测试、删除。保存即生效
struct WebSettingsPage: View {
    let model: WebSettingsModel
    @State private var editing: WebService?
    @State private var removal: WebService?

    var body: some View {
        Form {
            if let problem = model.problem {
                Section {
                    Warning(problem)
                    if model.isBroken { Button("另存旧内容,重新配置") { model.discardBroken() } }
                }
            }
            choiceSection
            serviceSection
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { WebServiceEditor(settings: model, service: $0) }
        .confirmationDialog("删除 \(removal?.name ?? "") 存着的内容?",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) { removal.map { model.remove($0) } }
        } message: {
            Text("钥匙串里这一家的 key(或填的地址)会删掉。")
        }
    }

    private var choiceSection: some View {
        Section {
            choice("搜索", \.searchSummary, selection: Binding(get: { model.config.search }, set: { model.setSearch($0) }))
            choice("读网页", \.fetchSummary, selection: Binding(get: { model.config.fetch }, set: { model.setFetch($0) }))
        } header: {
            Text("正在用")
        } footer: {
            SectionFooter("搜索词与要读的网址会发给选中的服务。选中的那家失败时如实报错,不会自动换一家。")
        }
    }

    @ViewBuilder
    private func choice(_ title: String, _ about: KeyPath<WebService, String>,
                        selection: Binding<String>) -> some View {
        Picker(selection: selection) {
            Text("不用").tag(WebConfig.off)
            ForEach(WebService.all) { Text($0.name).tag($0.id) }
        } label: {
            Text(title)
            if let summary = WebService.named(selection.wrappedValue)?[keyPath: about] {
                Text(summary).foregroundStyle(SurfaceColors.secondaryText)
            }
        }
        if let missing = model.missing(selection.wrappedValue) { Warning(missing) }
    }

    private var serviceSection: some View {
        Section {
            ForEach(WebService.all) { service in
                SettingsRow(title: service.name, detail: model.address(service), status: model.state(service),
                            note: WebTestCaption.text(model.tests[service.id]), noteLineLimit: nil,
                            edit: { editing = service },
                            remove: model.canRemove(service) ? { removal = service } : nil) {
                    Button("测试") { Task { await model.test(service) } }
                        .controlSize(.small)
                        .disabled(model.tests[service.id] == .running)
                        .help("搜一次、读一次 example.com,看通不通")
                }
            }
        } header: {
            Text("服务")
        }
    }
}

/// 测试结果的一句话
enum WebTestCaption {
    static func text(_ state: WebSettingsModel.TestState?) -> String? {
        switch state {
        case nil: nil
        case .running: "正在测试…"
        case .failed(let why): why
        case .done(.failed(let search), .failed(let fetch)): both(search, fetch)
        case .done(let search, let fetch): line("搜索", search) + ";" + line("读网页", fetch)
        }
    }

    /// 两项都没通:原因一样只说一次;不一样时第二句去掉重复的服务名
    private static func both(_ search: String, _ fetch: String) -> String {
        guard search != fetch else { return "搜索、读网页都没通:\(search)" }
        let name = search.prefix { $0 != ":" } + ":"
        let rest = fetch.hasPrefix(name) ? String(fetch.dropFirst(name.count)) : fetch
        return "搜索没通:\(search);读网页没通:\(rest)"
    }

    private static func line(_ name: String, _ check: WebSettingsModel.Check) -> String {
        switch check {
        case .passed(let seconds): String(format: "%@通了,%.1f 秒", name, seconds)
        case .failed(let why): "\(name)没通:\(why)"
        }
    }
}

/// 一家服务的弹窗:填 key 或地址,当场能试
struct WebServiceEditor: View {
    let settings: WebSettingsModel
    let service: WebService
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var address = ""
    @State private var saveProblem: String?

    private var needsAddress: Bool {
        if case .address = service.requirement { return true }
        return false
    }

    var body: some View {
        EditorFrame(title: service.name, isSaving: false, problems: [], cancel: { dismiss() }, save: save,
                    failure: saveProblem) {
            if needsAddress {
                Hinted(hint: "你自己跑的服务的地址;http 只许本机,别处要 https") {
                    TextField("服务地址", text: $address)
                }
            } else {
                Hinted(hint: "只存在钥匙串里,只发给 \(service.name)") {
                    SecureField("API key", text: $key, prompt: Text(settings.hasKey(service) ? "已保存,留空不改" : "贴在这里"))
                }
            }
            if let page = service.homepage {
                Link(needsAddress ? "怎么安装" : "去申请 key", destination: page)
            }
            HStack {
                Button("测试") {
                    Task { await settings.test(service, key: key, address: needsAddress ? address : nil) }
                }
                .disabled(shown == .running)
                if let caption = WebTestCaption.text(shown) {
                    Text(caption).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                }
            }
        }
        .frame(width: 480, height: 320)
        .onAppear { if needsAddress { address = settings.address(service) } }
        .onDisappear { settings.discardDraft(service) }
    }

    /// 没保存的那份试过就看它,否则看列表里那份
    private var shown: WebSettingsModel.TestState? {
        settings.draftTests[service.id] ?? settings.tests[service.id]
    }

    private func save() {
        do {
            try settings.save(service, key: key, address: address)
            dismiss()
        } catch {
            saveProblem = (error as? WebConfigError)?.errorDescription ?? ModelKeyError.describe(error)
        }
    }
}
