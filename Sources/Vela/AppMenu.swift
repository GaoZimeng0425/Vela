import SwiftUI
import HotkeyCenter
import Permissions
import UsageStats

/// 菜单栏菜单:状态 / 热键 / 今日统计 + 快捷指令 + 设置… + 退出。配置都在设置窗口(工单 17)。
struct AppMenu: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.openWindow) private var openWindow
    @State private var todayStats = DayStats()
    @State private var totalStats = DayStats()

    var body: some View {
        Group {
            statusRow
            hotkeyRow
            statsText
            Divider()
            shortcutsMenu
            Divider()
            settingsButton
            quitButton
        }
        .task {
            await env.permissions.refresh()
            todayStats = await env.stats.today()
            totalStats = await env.stats.total()
            await env.refreshShortcuts()
        }
    }

    // MARK: - 各区块

    /// 权限缺失时可点,直达设置的权限页。
    @ViewBuilder
    private var statusRow: some View {
        let missing = PermissionSummary.actionableMissing(in: env.permissionReports)
        if missing.isEmpty {
            Text(env.menuTitle)
        } else {
            Button("⚠️ 权限未齐(\(missing.count))— 去设置") { SettingsWindow.open(openWindow, at: .permissions) }
        }
    }

    /// 三个热键的当前组合;可点,直达设置的热键页。一个都没录时直接提示去设置。
    private var hotkeyRow: some View {
        let labels = HotkeyAction.allCases.map { "\($0.displayName) \(env.hotkeyLabels[$0] ?? "未设置")" }
        let title = env.hotkeyLabels.isEmpty ? "⌨️ 还没设置热键 — 去设置" : "⌨️ " + labels.joined(separator: " · ")
        return Button(title) { SettingsWindow.open(openWindow, at: .hotkeys) }
    }

    private var settingsButton: some View {
        Button("设置…") { SettingsWindow.open(openWindow) }
            .keyboardShortcut(",")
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

    private var quitButton: some View {
        Button("退出 Vela") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

}
