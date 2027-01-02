import StatusSurface
import SwiftUI

/// 设置窗口的分页(侧栏顺序即声明顺序)。
enum SettingsPage: String, CaseIterable, Identifiable {
    case hotkeys, permissions, alwaysAllow, models, web, agentConfig, plugins, triggers, phone, routes, calendar, memory, usage, preview, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hotkeys: "热键"
        case .permissions: "权限"
        case .alwaysAllow: "始终允许"
        case .models: "模型"
        case .web: "联网"
        case .agentConfig: "Agent 配置"
        case .routes: "路由表"
        case .plugins: "插件"
        case .triggers: "Webhook 与定时"
        case .phone: "手机"
        case .calendar: "日程"
        case .memory: "记忆"
        case .usage: "用量"
        case .preview: "界面预览"
        case .general: "通用"
        }
    }

    var symbol: String {
        switch self {
        case .hotkeys: "keyboard"
        case .permissions: "lock.shield"
        case .alwaysAllow: "checkmark.shield"
        case .models: "brain"
        case .web: "globe"
        case .agentConfig: "person.text.rectangle"
        case .routes: "arrow.triangle.branch"
        case .plugins: "puzzlepiece.extension"
        case .triggers: "clock.arrow.circlepath"
        case .phone: "iphone"
        case .calendar: "calendar"
        case .memory: "brain.head.profile"
        case .usage: "chart.bar.xaxis"
        case .preview: "square.grid.2x2"
        case .general: "gearshape"
        }
    }
}

/// 打开设置窗口(单例 Window 场景;已打开则前置)。
/// 菜单栏(accessory)app 开窗口不会到前台、录制框也拿不到键盘:同 NemoNotch,窗口在时切 regular
/// 并强制激活(Dock 里临时出现图标),关掉切回 accessory。
enum SettingsWindow {
    static let id = "settings"
    /// 当前分页(@AppStorage 共享:从菜单跳到指定分页、重开窗口回到上次的分页)
    static let pageKey = "vela.settings.selectedPage"

    @MainActor
    static func open(_ openWindow: OpenWindowAction, at page: SettingsPage? = nil) {
        if let page { UserDefaults.standard.set(page.rawValue, forKey: pageKey) }
        openWindow(id: id)
        bringToFront()
    }

    /// 系统可能不批准激活(macOS 14 起的协作式激活:前台 app 不让位就不切),所以窗口本身也提到最上层;
    /// 用户一点窗口(比如点录制框)就会激活,录制照常进行。
    @MainActor
    static func bringToFront() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { raise() }
    }

    /// 提到最前。对话窗口置顶时层级比普通窗口高,设置窗口先跟到同一层级,同层级里后提的在前(ADR-0021 第 7 条)。
    /// 层级不另记,每次现看对话窗口的:SwiftUI 关掉重开还是同一扇窗,上回的层级会留着
    @MainActor
    static func raise() {
        let chat = NSApp.windows.first { $0.isVisible && $0.delegate is ChatWindowController }
        follow(chat?.level ?? .normal)
        // 缩放键变灰。不用 SwiftUI 的 windowResizeBehavior:它连拖边改大小一起禁掉(macOS 27.3 实测)
        window?.standardWindowButton(.zoomButton)?.isEnabled = false
        window?.orderFrontRegardless()
    }

    /// 跟到对话窗口的层级。系统会把改了层级的窗口放到新层级的最前:之后要让对话窗口在前的,自己再提一次
    @MainActor
    static func follow(_ level: NSWindow.Level) {
        guard let window, window.level != level else { return }
        window.level = level
    }

    @MainActor
    private static var window: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains(id) == true }
    }

    /// 对话窗口还开着就保持普通应用(`AppWindows`,ADR-0021)。
    @MainActor
    static func didClose() {
        AppWindows.restoreAccessoryIfNoWindows()
    }
}

/// 设置窗口的两栏:左边的分页、右边那一页。只管摆法
struct SettingsColumns<Detail: View>: View {
    @Binding var page: SettingsPage?
    @ViewBuilder let detail: (SettingsPage) -> Detail

    var body: some View {
        NavigationSplitView {
            List(SettingsPage.allCases, selection: $page) { page in
                Label(page.title, systemImage: page.symbol).tag(page)
            }
            // 最窄也放得下最长的名字「Webhook 与定时」:系统的边栏图标大小选小、中、大时各要 144、162、178(macOS 27.3 实测)
            .navigationSplitViewColumnWidth(min: 180, ideal: 180, max: 240)
        } detail: {
            // 边栏加宽不从内容区里挤。最窄 508,是最宽的那一页「界面预览」自己要的,再窄左右的留白就被裁掉;连边栏正好是窗口默认的 688
            detail(page ?? .hotkeys).frame(minWidth: 508)
        }
    }
}

/// 设置窗口外壳:侧栏分页 + 详情(NemoNotch 同构的精简版)。
/// 只管长相:把应用切到前台、关窗后切回去,写在窗口场景上(main.swift),测试装这一份不会抢用户的焦点
struct SettingsView: View {
    @AppStorage(SettingsWindow.pageKey) private var pageRaw = SettingsPage.hotkeys.rawValue

    private var page: Binding<SettingsPage?> {
        Binding(
            get: { SettingsPage(rawValue: pageRaw) ?? .hotkeys },
            set: { pageRaw = ($0 ?? .hotkeys).rawValue }
        )
    }

    var body: some View {
        SettingsColumns(page: page) { current in
            detail(for: current)
                .scrollContentBackground(.hidden) // 表单自己的不透明底:撤掉才看得见窗口的玻璃
                .scrollFade(.bottom) // 顶上归条底下的过渡,下边归这个
                // 标题栏底下与对话窗口的顶栏同一种过渡;系统自带的会在下沿画一道线,藏掉
                .modifier(BarFade())
                .id(current) // 每一页的滚动视图是各自的,过渡跟着页重新贴
                .navigationTitle(current.title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .modifier(WindowGlass())
        // 最小化键变灰、不进全屏(苹果规范 settings.md › macOS);缩放键在 SettingsWindow.raise 里变灰
        .windowMinimizeBehavior(.disabled)
        .windowFullScreenBehavior(.disabled)
    }

    @ViewBuilder
    private func detail(for page: SettingsPage) -> some View {
        switch page {
        case .hotkeys: HotkeySettingsPage()
        case .permissions: PermissionsSettingsPage()
        case .alwaysAllow: AlwaysAllowSettingsPage()
        case .models: ModelSettingsPage(model: AppEnvironment.shared.modelSettings)
        case .web: WebSettingsPage()
        case .agentConfig: AgentConfigSettingsPage()
        case .routes: RoutesSettingsPage(model: AppEnvironment.shared.routeSettings)
        case .plugins:
            PluginsSettingsPage(model: AppEnvironment.shared.pluginSettings,
                                agentConfig: AppEnvironment.shared.agentConfigSettings)
        case .triggers: TriggersSettingsPage()
        case .calendar: CalendarSettingsPage()
        case .memory: MemorySettingsPage()
        case .usage: UsageSettingsPage()
        case .phone: PhoneSettingsPage()
        case .preview: PreviewSettingsPage()
        case .general: GeneralSettingsPage()
        }
    }
}
