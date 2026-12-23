import AppKit
import HotkeyCenter
import KeyboardShortcuts
import Permissions
import Session
import SwiftUI
import UsageStats

/// 菜单栏菜单:状态 / 热键 / 今日统计 + 快捷指令 + 设置… + 退出。
/// 图标统一 SF Symbols(图标语义 = 功能,状态语义 = 会话形态);配置都在设置窗口(工单 17)。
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
            ChatWindowMenuButton { env.chatWindow.show() }
            TaskPanelMenu(settings: env.taskPanel.settings)
            StartOverMenuButton(feed: env.chatFeed, main: env.agents.main) { env.startOverAgent() }
            SettingsMenuButton()
            quitButton
        }
        .registersSettingsOpener() // 对话窗口的 /settings、/model 经它打开设置
        .task {
            await env.permissions.refresh()
            todayStats = await env.stats.today()
            totalStats = await env.stats.total()
            await env.refreshShortcuts()
        }
    }

    // MARK: - 各区块

    /// 当前会话状态(图标随状态切换);权限缺失时可点,直达设置的权限页。
    @ViewBuilder
    private var statusRow: some View {
        let missing = PermissionSummary.actionableMissing(in: env.permissionReports)
        if missing.isEmpty {
            Label(env.menuTitle, systemImage: env.menuIcon)
        } else {
            Button {
                SettingsWindow.open(openWindow, at: .permissions)
            } label: {
                Label("权限未齐(\(missing.count))— 去设置", systemImage: "exclamationmark.triangle.fill")
            }
        }
    }

    /// 三个热键的当前组合;可点,直达设置的热键页。一个都没录时直接提示去设置。
    private var hotkeyRow: some View {
        Button {
            SettingsWindow.open(openWindow, at: .hotkeys)
        } label: {
            if env.hotkeyLabels.isEmpty {
                Label("还没设置热键 — 去设置", systemImage: "keyboard")
            } else {
                let labels = HotkeyAction.allCases.map { "\($0.displayName) \(env.hotkeyLabels[$0] ?? "未设置")" }
                Label(labels.joined(separator: " · "), systemImage: "keyboard")
            }
        }
    }

    private var statsText: Label<Text, Image>? {
        guard totalStats.sessions > 0 else { return nil }
        let saved = env.stats.estimatedMinutesSaved(totalStats)
        // 写明是听写的统计:ADR-0026 之后「用量」专指模型 token,不再拿它说听写(第 3 节)
        return Label(
            "今日听写 \(todayStats.sessions) 次 · \(todayStats.characters) 字(累计 \(totalStats.characters) 字,省约 \(saved) 分钟)",
            systemImage: "chart.bar.fill"
        )
    }

    @ViewBuilder
    private var shortcutsMenu: some View {
        if let result = env.shortcutResult {
            Text(result)
        }
        ShortcutsSection()
    }

    private var quitButton: some View {
        Button("退出 Vela") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// 应用主菜单:对话窗口或设置窗口在前台时(应用切成了普通应用)屏幕顶上那一条。设置、对话窗口、重新开始对话、任务面板
/// 与菜单栏图标的下拉菜单用同一个件(苹果规范 the-menu-bar.md › App-specific menus);那边没展开时,快捷键由这里接
struct MainMenuCommands: Commands {
    let env: AppEnvironment

    var body: some Commands {
        CommandGroup(replacing: .appSettings) { SettingsMenuButton() }
        // 只有单扇窗口的场景,系统不给「文件」菜单,Cmd+W 就没人接(macOS 27.3 实测):自己补「关闭」
        CommandGroup(replacing: .saveItem) { CloseWindowMenuButton() }
        CommandMenu("对话") {
            ChatWindowMenuButton { env.chatWindow.show() }
            Divider()
            StartOverMenuButton(feed: env.chatFeed, main: env.agents.main) { env.startOverAgent() }
        }
        CommandGroup(after: .windowArrangement) { TaskPanelMenu(settings: env.taskPanel.settings) }
    }
}

/// 「设置…」:菜单栏图标的下拉菜单与应用主菜单共用。走对话窗口 /settings 用的那个打开器,设置窗口开着就提到前面
struct SettingsMenuButton: View {
    var body: some View {
        Button {
            AppEnvironment.settingsOpener.open(at: nil)
        } label: {
            Label("设置…", systemImage: "gearshape")
        }
        .keyboardShortcut(",")
    }
}

/// 「对话窗口」(ADR-0021)。录了热键就显示在系统的键位列;只是显示,按下仍由全局热键自己接(开着时按是收起)
struct ChatWindowMenuButton: View {
    let open: @MainActor () -> Void

    var body: some View {
        Button(action: open) {
            Label("对话窗口", systemImage: "bubble.left.and.text.bubble.right")
        }
        .globalKeyboardShortcut(.velaChatWindow)
    }
}

/// 「重新开始对话」:主 Agent 的长期会话跑偏了脱身用——当前这本账归档、另起一本(旧记录照常保留到期,记忆不动)。
/// 主 Agent 忙时(有一轮在跑、手动压缩在进行)做不了,变灰
struct StartOverMenuButton: View {
    private let feed: ChatFeed
    private let main: MainAgentRunner
    private let startOver: @MainActor () -> Void
    @State private var isBusy: Bool

    init(feed: ChatFeed, main: MainAgentRunner, startOver: @escaping @MainActor () -> Void) {
        self.feed = feed
        self.main = main
        self.startOver = startOver
        _isBusy = State(initialValue: Self.isBusy(main))
    }

    var body: some View {
        Button(action: startOver) {
            Label("重新开始对话", systemImage: "arrow.counterclockwise")
        }
        .disabled(isBusy)
        .onReceive(feed.$isRunning) { isBusy = $0 || Self.isBusy(main) }
        // 主 Agent 自己不发变化:消息列表停下之后它还要收个尾,手动压缩也不经消息列表。菜单每次打开照当时的重看一遍
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in isBusy = Self.isBusy(main) }
    }

    private static func isBusy(_ main: MainAgentRunner) -> Bool { main.isRunning || main.isCompacting }
}

/// 「关闭」(Cmd+W):关正在用的那扇窗口。任务面板从不拿键盘,不会被它关掉
struct CloseWindowMenuButton: View {
    /// 正在用的是哪一扇(测试进程不在前台,由测试给)
    var front: @MainActor () -> NSWindow? = { NSApp.keyWindow }

    var body: some View {
        Button {
            front()?.performClose(nil)
        } label: {
            Label("关闭", systemImage: "xmark")
        }
        .keyboardShortcut("w")
    }
}

/// 任务面板子菜单:开关 + 三种显示样式(记住上次选的)
struct TaskPanelMenu: View {
    @ObservedObject var settings: TaskPanelSettings

    var body: some View {
        Menu {
            Toggle("显示任务面板", isOn: Binding(get: { settings.isOpen }, set: { settings.setOpen($0) }))
            Divider()
            Picker("显示样式", selection: Binding(get: { settings.style }, set: { settings.setStyle($0) })) {
                ForEach(TaskPanelStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("任务面板", systemImage: "rectangle.stack")
        }
    }
}

/// 快捷指令子菜单(有列表 = 高亮 bolt,空 = 灰 bolt + 引导文案)
private struct ShortcutsSection: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        if env.shortcutNames.isEmpty {
            Menu {
                Text("(列表为空或加载失败)")
                refreshButton
            } label: {
                Label("快捷指令", systemImage: "bolt")
            }
        } else {
            Menu {
                ForEach(env.shortcutNames, id: \.self) { name in
                    Button(name) { Task { await env.runShortcut(name) } }
                }
                Divider()
                refreshButton
            } label: {
                Label("快捷指令(\(env.shortcutNames.count))", systemImage: "bolt.fill")
            }
        }
    }

    private var refreshButton: some View {
        Button {
            Task { await env.refreshShortcuts() }
        } label: {
            Label("刷新列表", systemImage: "arrow.clockwise")
        }
    }
}
