import SwiftUI
import Permissions

/// 权限页:逐项状态,缺失项整行可点(未决定 → 弹系统确认框;拒绝过 → 直达系统设置);巡检 5s,授权后自动刷新。
struct PermissionsSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        Form {
            Section {
                ForEach(PermissionCopy.rows(for: env.permissionReports), id: \.item) { row in
                    if let action = row.action {
                        Button(row.title) { perform(action, for: row.item) }
                    } else {
                        Text(row.title)
                    }
                }
            } footer: {
                Text("在系统设置里开启后,这里几秒内自动变绿,无需重启。")
            }
        }
        .formStyle(.grouped)
        .task { await env.permissions.refresh() }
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
