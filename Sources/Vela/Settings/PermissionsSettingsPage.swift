import Permissions
import StatusSurface
import SwiftUI

/// 权限页:逐项状态,缺失项整行可点(未决定 → 弹系统确认框;拒绝过 → 直达系统设置);巡检 5s,授权后自动刷新。
struct PermissionsSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        Form {
            Section {
                ForEach(PermissionCopy.rows(for: env.permissionReports), id: \.item) { row in
                    if let action = row.action {
                        Button {
                            perform(action, for: row.item)
                        } label: {
                            stateLabel(row.title, symbol: Self.stateIcon(for: action), tint: Self.stateTint(for: action))
                        }
                    } else {
                        stateLabel(row.title, symbol: "checkmark.circle.fill", tint: SurfaceColors.green)
                    }
                }
            } footer: {
                SectionFooter("在系统设置里开启后,这里的图标几秒内自动变绿,无需重启。")
            }
        }
        .formStyle(.grouped)
        .task { await env.permissions.refresh() }
    }

    /// 一项权限:颜色只给图标,名称用主色
    private func stateLabel(_ title: String, symbol: String, tint: Color) -> some View {
        Label {
            Text(title).foregroundStyle(.primary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
    }

    /// 状态由图标的形状与颜色承担(标题文案不再携带 emoji)
    private static func stateIcon(for action: PermissionRow.Action) -> String {
        switch action {
        case .requestAuthorization: "exclamationmark.triangle.fill"
        case .openSettings: "xmark.octagon.fill"
        }
    }

    private static func stateTint(for action: PermissionRow.Action) -> Color {
        switch action {
        case .requestAuthorization: SurfaceColors.orange
        case .openSettings: SurfaceColors.red
        }
    }

    private func perform(_ action: PermissionRow.Action, for item: PermissionItem) {
        switch action {
        case .requestAuthorization:
            Task {
                // 系统确认框没弹出来(比如已被策略静默)时,兜底直达系统设置
                if await env.permissions.requestAuthorization(for: item) != .ok {
                    env.permissions.deepLink(to: item)
                }
            }
        case .openSettings:
            env.permissions.deepLink(to: item)
        }
    }
}
