import SwiftUI
import Permissions
import Speaker
import UsageStats

/// 菜单栏菜单:状态行 + 今日统计 + 快捷指令 + 声音开关 + 权限/退出
struct AppMenu: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var permissionReports: [PermissionReport] = []
    @State private var todayStats = DayStats()
    @State private var totalStats = DayStats()
    @AppStorage(NSSoundFeedback.enabledKey) private var soundEnabled = true

    var body: some View {
        Group {
            statusText
            statsText
            Divider()
            shortcutsMenu
            Divider()
            soundToggle
            permissionButton
            quitButton
        }
        .task {
            permissionReports = await env.permissions.snapshot()
            todayStats = await env.stats.today()
            totalStats = await env.stats.total()
            await env.refreshShortcuts()
        }
    }

    // MARK: - 各区块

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

    private var statsText: Text? {
        guard totalStats.sessions > 0 else { return nil }
        let saved = env.stats.estimatedMinutesSaved(totalStats)
        return Text("🎙 今日 \(todayStats.sessions) 次 · \(todayStats.characters) 字"
            + "(累计 \(totalStats.characters) 字,省 ≈\(saved) 分钟)")
    }

    @ViewBuilder
    private var shortcutsMenu: some View {
        if let result = env.shortcutResult {
            Text(result)
        }
        if env.shortcutNames.isEmpty {
            Menu("⚡️ 快捷指令") {
                Text("(列表为空或加载失败)")
                Button("刷新列表") { Task { await env.refreshShortcuts() } }
            }
        } else {
            Menu("⚡️ 快捷指令(\(env.shortcutNames.count))") {
                ForEach(env.shortcutNames, id: \.self) { name in
                    Button(name) { Task { await env.runShortcut(name) } }
                }
                Divider()
                Button("刷新列表") { Task { await env.refreshShortcuts() } }
            }
        }
    }

    private var soundToggle: some View {
        Toggle(isOn: $soundEnabled) {
            Text("声音反馈")
        }
    }

    private var permissionButton: some View { Button("权限设置…") { openPermissions() } }

    private var quitButton: some View {
        Button("退出 VoiceOS") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func openPermissions() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
