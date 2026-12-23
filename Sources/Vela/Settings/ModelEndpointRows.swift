import Provider
import StatusSurface
import SwiftUI

/// 接口地址一行:非法时行下红字
struct ModelAddressRow: View {
    let title: String
    let hint: String
    /// 框空着时的灰字
    let placeholder: String
    @Bindable var model: ModelAddressFieldModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Hinted(hint: hint) {
                TextField(title, text: $model.text, prompt: Text(placeholder))
                    .focused($focused)
                    .onSubmit { model.commit() }
            }
            if let problem = model.problem {
                Text(problem).font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.red)
            }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { model.commit() }
        }
        .onDisappear { model.commit() }
    }
}

/// API key 一行:输入、保存、删除、现状。存着的 key 永远不回显
struct ModelKeyRow: View {
    let title: String
    /// 上面的地址改了还没提交:这时存会存给旧地址,先不让存
    let addressPending: Bool
    @Bindable var model: ModelKeyFieldModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                SecureField(title, text: $model.draft, prompt: Text("在这里粘贴"))
                    .onSubmit { if !addressPending { model.save() } }
                Button("保存") { model.save() }.disabled(model.draft.isEmpty || addressPending)
                if model.status == .keychain || model.status == .unreadable {
                    Button("删除", role: .destructive) { model.remove() }
                }
            }
            .controlSize(.small)
            .disabled(model.endpoint == nil)
            Text(caption).font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
            ForEach(advice, id: \.self) { line in
                Text(line).font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
            }
            if let problem = model.problem {
                Text(problem).font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.red)
            }
        }
    }

    private var advice: [String] {
        var lines: [String] = []
        if model.hasLeftoverEnvironmentKey {
            lines.append("环境变量或 ~/.zshrc 里还有 ZAI_API_KEY,已经用不上了,那一行可以自己删掉。")
        }
        if model.endpoint?.isLoopback == true && model.status == .missing {
            lines.append("不校验 key 的本机服务,随便填一个就行。")
        }
        return lines
    }

    private var caption: String {
        if addressPending { return "地址改了还没确认:在地址框里按回车,再存 key" }
        guard let endpoint = model.endpoint else { return "先把接口地址改对" }
        let state: String
        switch model.status {
        case .keychain: state = "已存进钥匙串"
        case .environment: state = "用的是环境变量或 ~/.zshrc 里的 ZAI_API_KEY"
        case .missing: state = "还没有 key"
        case .unreadable: state = "钥匙串读不出来"
        }
        return "存给 \(endpoint.origin) · \(state)"
    }
}
