import AgentCore
import StatusSurface
import SwiftUI

/// 弹窗「能让它做」里的一行:名字、说明、这个动作的权限选单
struct PluginActionRow: View {
    let action: PluginActionInfo
    @Binding var permission: ActionPermission

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(action.name).font(DesignTokens.Typography.mono)
                // Vela 的提示带图标、排在前面;作者的说明是灰字,冒充不了
                ForEach(Self.hints(action, chosen: permission), id: \.self) { hint in
                    StatusCaption(hint.text, symbol: hint.warns ? "exclamationmark.triangle.fill" : "info.circle",
                                  tint: hint.warns ? SurfaceColors.amber : SurfaceColors.secondaryText)
                }
                Caption(action.summary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Picker("\(action.name) 的权限", selection: $permission) {
                ForEach(ActionPermission.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
    }

    struct Hint: Hashable {
        let text: String
        var warns = false
    }

    /// Vela 自己的提示:只在有话说时写
    static func hints(_ action: PluginActionInfo, chosen: ActionPermission) -> [Hint] {
        var hints: [Hint] = switch action.suggested {
        case .ask: [Hint(text: "作者建议每次都问")]
        case .deny: [Hint(text: "作者建议不允许")]
        case .allow: [Hint(text: "作者建议直接允许")]
        case .follow, nil: []
        }
        if action.highRisk, chosen == .follow { hints.append(Hint(text: "名字像发送、删除这类,跟随时每次都问")) }
        if action.highRisk, chosen == .allow { hints.append(Hint(text: "它会不问你就做", warns: true)) }
        return hints
    }
}
