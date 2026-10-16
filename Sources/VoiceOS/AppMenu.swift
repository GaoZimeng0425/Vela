import SwiftUI
import Permissions

/// 菜单栏菜单(I7 联动:状态浮窗回写的 menuTitle、启动错误、权限红点)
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
        if let err = env.startupError {
            return Text("⚠️ \(err)")
        }
        let missing = permissionReports.filter { $0.state != .ok && $0.state != .needsManualCheck }
        if !missing.isEmpty {
            return Text("⚠️ 权限未齐(\(missing.count))")
        }
        return Text(env.menuTitle)
    }

    private func openPermissions() {
        // I1 提供 deepLink;菜单直达录屏锚点(最常缺项)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
