import SwiftUI
import Permissions

/// 菜单栏菜单(M1:权限状态 + 退出;听写状态文案由 I7 接 Session 后联动)
struct AppMenu: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var permissionReports: [PermissionReport] = []

    var body: some View {
        Group {
            statusText
            Divider()
            Button("权限设置…") { openPermissions() }
            Button("退出 VoiceOS") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .task { permissionReports = await env.permissions.snapshot() }
    }

    private var statusText: Text {
        let missing = permissionReports.filter { $0.state != .ok }
        return missing.isEmpty
            ? Text("VoiceOS 就绪")
            : Text("⚠️ 权限未齐(\(missing.count))")
    }

    private func openPermissions() {
        // I1 会提供 deepLink;M1 骨架先打开隐私设置主面板
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
            NSWorkspace.shared.open(url)
        }
    }
}
