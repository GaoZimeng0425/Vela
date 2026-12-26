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
                Caption(action.summary)
                ForEach(Self.hints(action, chosen: permission), id: \.self) { Caption($0) }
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

    /// 行下的小字:只在有话说时写
    static func hints(_ action: PluginActionInfo, chosen: ActionPermission) -> [String] {
        var hints: [String] = switch action.suggested {
        case .ask: ["作者建议每次都问"]
        case .deny: ["作者建议不允许"]
        case .allow: ["作者建议直接允许"]
        case .follow, nil: []
        }
        if action.highRisk, chosen == .follow { hints.append("名字像发送、删除这类,跟随时每次都问") }
        if action.highRisk, chosen == .allow { hints.append("它会不问你就做") }
        return hints
    }
}
