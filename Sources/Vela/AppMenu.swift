import SwiftUI
import Permissions
import Speaker
import UsageStats

/// 菜单栏菜单:状态行 + 今日统计 + 权限清单 + 快捷指令 + 声音开关 + 退出
struct AppMenu: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var todayStats = DayStats()
    @State private var totalStats = DayStats()
    @AppStorage(NSSoundFeedback.enabledKey) private var soundEnabled = true

    var body: some View {
        Group {
            statusText
            statsText
            Divider()
            permissionSection
            Divider()
            shortcutsMenu
            Divider()
            soundToggle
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

    private var statusText: Text {
        if let err = env.startupError {
            return Text("⚠️ \(err)")
        }
        let missing = PermissionSummary.actionableMissing(in: env.permissionReports)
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

    /// 逐项权限:已授权只显示;缺失项可点(未决定 → 弹系统确认框;拒绝过/无法检测 → 直达系统设置)。
    @ViewBuilder
    private var permissionSection: some View {
        Text("权限")
        ForEach(PermissionCopy.menuRows(for: env.permissionReports), id: \.item) { row in
            if let action = row.action {
                Button(row.title) { perform(action, for: row.item) }
            } else {
                Text(row.title)
            }
        }
        if env.needsRestartForHotkeys {
            Button("🔄 重启 Vela 以启用热键") { env.relaunch() }
        }
    }

    private func perform(_ action: PermissionMenuRow.Action, for item: PermissionItem) {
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

    private var quitButton: some View {
        Button("退出 Vela") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

}
