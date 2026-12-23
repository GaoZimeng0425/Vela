import Provider
import StatusSurface
import SwiftUI

/// 接口地址一行:非法时行下红字
struct ModelAddressRow: View {
    let title: String
    let hint: String
    @Bindable var model: ModelAddressFieldModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Hinted(hint: hint) { TextField(title, text: $model.text) }
            if let problem = model.problem {
                Text(problem).font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.red)
            }
        }
    }
}

/// API key 一行:输入、保存、删除、现状。存着的 key 永远不回显
struct ModelKeyRow: View {
    let title: String
    @Bindable var model: ModelKeyFieldModel

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                SecureField(title, text: $model.draft)
                    .onSubmit { model.save() }
                Button("保存") { model.save() }.disabled(model.draft.isEmpty)
                if model.status == .keychain || model.status == .unreadable {
                    Button("删除", role: .destructive) { model.remove() }
                }
            }
            .controlSize(.small)
            .disabled(model.endpoint == nil)
            Text(caption).font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
            if let problem = model.problem {
                Text(problem).font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.red)
            }
        }
    }

    private var caption: String {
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
