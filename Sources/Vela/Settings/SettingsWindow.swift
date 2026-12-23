import StatusSurface
import SwiftUI

/// 设置窗口的分页(侧栏顺序即声明顺序)。
enum SettingsPage: String, CaseIterable, Identifiable {
    case hotkeys, permissions, alwaysAllow, models, agentConfig, triggers, phone, preview, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hotkeys: "热键"
        case .permissions: "权限"
        case .alwaysAllow: "始终允许"
        case .models: "模型"
        case .agentConfig: "Agent 配置"
        case .triggers: "Webhook 与定时"
        case .phone: "手机"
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
        case .agentConfig: "person.text.rectangle"
        case .triggers: "clock.arrow.circlepath"
        case .phone: "iphone"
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
        DispatchQueue.main.async {
            NSApp.windows.first { $0.identifier?.rawValue.contains(id) == true }?.orderFrontRegardless()
        }
    }

    /// 对话窗口还开着就保持普通应用(`AppWindows`,ADR-0021)。
    @MainActor
    static func didClose() {
        AppWindows.restoreAccessoryIfNoWindows()
    }
}

/// 标题栏底下的那层玻璃:盖住标题栏那一条的高(详情的顶部安全区),标题由系统画在它上面
private struct TitlebarGlass: View {
    var body: some View {
        GeometryReader { proxy in
            FadingBarGlass()
                .frame(height: proxy.safeAreaInsets.top)
                .offset(y: -proxy.safeAreaInsets.top)
        }
        .allowsHitTesting(false)
    }
}

/// 设置窗口外壳:侧栏分页 + 详情(NemoNotch 同构的精简版)。
struct SettingsView: View {
    @AppStorage(SettingsWindow.pageKey) private var pageRaw = SettingsPage.hotkeys.rawValue

    private var page: Binding<SettingsPage?> {
        Binding(
            get: { SettingsPage(rawValue: pageRaw) ?? .hotkeys },
            set: { pageRaw = ($0 ?? .hotkeys).rawValue }
        )
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsPage.allCases, selection: page) { page in
                Label(page.title, systemImage: page.symbol).tag(page)
            }
            .navigationSplitViewColumnWidth(min: 140, ideal: 160, max: 200)
        } detail: {
            let current = page.wrappedValue ?? .hotkeys
            detail(for: current)
                .navigationTitle(current.title)
                // 标题栏底下与对话窗口的顶栏同一种过渡:系统自带的会在下沿画一道线,换成往下没入的玻璃(见 FadingBarGlass)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .overlay { TitlebarGlass() }
        }
        .onAppear { SettingsWindow.bringToFront() }
        .onDisappear { SettingsWindow.didClose() }
    }

    @ViewBuilder
    private func detail(for page: SettingsPage) -> some View {
        switch page {
        case .hotkeys: HotkeySettingsPage()
        case .permissions: PermissionsSettingsPage()
        case .alwaysAllow: AlwaysAllowSettingsPage()
        case .models: ModelSettingsPage(model: AppEnvironment.shared.modelSettings)
        case .agentConfig: AgentConfigSettingsPage()
        case .triggers: TriggersSettingsPage()
        case .phone: PhoneSettingsPage()
        case .preview: CaptionStateGallery()
        case .general: GeneralSettingsPage()
        }
    }
}
