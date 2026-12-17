import AgentCore
import HotkeyCenter
import StatusSurface
import SwiftUI

/// 对话窗口输入框下方的权限档菜单(ADR-0025):一粒胶囊显示当前档,点开是自绘的下拉单(PermissionMenuList)。
/// 不用系统菜单:它是半透明的,会把后面卡片的颜色透上来;自绘的底不透明,样子照 ZCode 的模式菜单。
/// 下拉单与「点别处收起」画在对话窗口内容那一层(见 ChatView.permissionMenuLayer),这里只管胶囊、把自己的位置报上去。
/// 只管当面发起的任务;定时、Webhook 起头的任务始终按「标准」。每次启动回到「标准」,这里不存档。
struct PermissionOptionsMenu: View {
    @ObservedObject var options: PermissionOptions
    /// 下拉单开没开(对话窗口内容持有:点别处、切走窗口、按 Esc 都在那边收起)
    @Binding var isOpen: Bool

    var body: some View {
        // 与同一排的语音按钮、发送按钮等高(DESIGN.md「浮层」):它是个下拉选择器,不是徽标
        Button { isOpen.toggle() } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: Self.symbol(for: options.mode))
                Text(options.mode.title)
                // 箭头前多让一档,与档名分开
                Image(systemName: "chevron.down").font(DesignTokens.Typography.iconXs)
                    .padding(.leading, DesignTokens.Spacing.xs)
            }
            .font(DesignTokens.Typography.label)
            .foregroundStyle(Self.tint(for: options.mode))
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(height: ChatStyle.controlHeight)
            // 点击区就是这 30pt 高的整条,不收成胶囊:选择器点四个角也该开
        }
        // 下拉单开着时胶囊保持悬停的样子(isOn)
        .buttonStyle(CapsuleButtonStyle(fill: DesignTokens.Colors.fillHover, isOn: isOpen))
        .anchorPreference(key: PermissionMenuAnchorKey.self, value: .bounds) { $0 }
        // 「定时与 Webhook 起头的任务始终按标准、每次启动回标准」原先写在系统菜单脚注里;下拉单照 ZCode 不带脚注,挪到这里
        .help("权限档:\(options.mode.title)——\(options.mode.detail)。定时与 Webhook 起头的任务始终按「标准」;每次启动回到「标准」")
        .accessibilityLabel("权限档")
        .accessibilityValue(options.mode.title)
    }

    /// 标准档不抢眼(说明文字的灰);放宽与收紧都用颜色提醒现在不是标准档
    private static func tint(for mode: PermissionMode) -> Color {
        switch mode {
        case .standard: DesignTokens.Colors.textSecondary
        case .autoApprove: DesignTokens.Colors.orange
        case .readOnly: DesignTokens.Colors.blue
        }
    }

    /// 档的图标:胶囊与下拉单里的行用同一个
    static func symbol(for mode: PermissionMode) -> String {
        switch mode {
        case .standard: "shield"
        case .autoApprove: "checkmark.shield"
        case .readOnly: "eye"
        }
    }
}

/// 胶囊在窗口里的位置:下拉单按它定位
struct PermissionMenuAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// 权限档的下拉单(照 ZCode 的模式菜单):深灰不透明的底加一圈细边,每档一行——图标、档名、一句说明,选中的那行右侧打勾。
/// 上下键移动的高亮与指针悬停共用同一行
struct PermissionMenuList: View {
    @ObservedObject var options: PermissionOptions
    @Binding var highlighted: Int
    let pick: (PermissionMode) -> Void

    var body: some View {
        VStack(spacing: 2) {
            ForEach(Array(PermissionMode.allCases.enumerated()), id: \.offset) { index, mode in
                Button { pick(mode) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: PermissionOptionsMenu.symbol(for: mode))
                            .font(DesignTokens.Typography.iconMd)
                            .frame(width: 18, height: 18)
                            .padding(.top, 1)
                            .foregroundStyle(.primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title).font(DesignTokens.Typography.body).foregroundStyle(.primary).lineLimit(1)
                            Text(mode.detail).font(DesignTokens.Typography.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        // 对勾的位置给每一行都留着(没选中的那行是透明的),三行的文字起止对齐
                        Image(systemName: "checkmark")
                            .font(DesignTokens.Typography.iconSm)
                            .foregroundStyle(.secondary)
                            .opacity(mode == options.mode ? 1 : 0)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                    .padding(.leading, 8)
                    .padding(.trailing, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(MenuRowHighlight(isOn: highlighted == index))
                .onHover { over in if over { highlighted = index } }
            }
        }
        .padding(4)
        .modifier(MenuSurface())
    }
}

/// 下拉单的底(DESIGN.md「下拉单」):不透明的中性深灰、一圈细边、下拉单的投影。
/// 权限档下拉单与输入框的命令弹窗共用这一份——同一个视觉概念全应用一种做法
struct MenuSurface: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(DesignTokens.Colors.menuSurface)  // 浮层的底色:中性深灰,不透明
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1))
                .shadow(color: Self.shadowColor, radius: Self.shadowRadius, y: Self.shadowOffsetY)
        )
    }

    /// 下拉单的投影(DESIGN.md「投影」:黑 28%、模糊 12、下移 4;没有令牌,具名放在用它的地方)
    private static let shadowColor = Color.black.opacity(0.28)
    private static let shadowRadius: CGFloat = 12
    private static let shadowOffsetY: CGFloat = 4
}

/// 下拉单里一行的高亮底(悬停与上下键共用同一行)
struct MenuRowHighlight: View {
    let isOn: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
            .fill(isOn ? DesignTokens.Colors.fillHover : .clear)
    }
}

/// 下拉单开着时接管几个键(照 ZCode 的下拉单):Esc 收起、上下键移动高亮、回车选中。
/// 装的是本应用的事件监视器,不动输入框的焦点;别的键照常放行。
/// 开着期间让出会话期的 Esc 打断键:它是全局热键,会先把 Esc 截走——菜单收不到,想收菜单的那一下还会打断运行
@MainActor
final class PermissionMenuKeys {
    enum Action { case close, down, up, confirm }
    private var monitor: Any?

    /// 这个按键对应哪个动作;不是下拉单管的键返回 nil
    nonisolated static func action(for event: NSEvent) -> Action? {
        switch event.keyCode {
        case 53: .close  // Esc
        case 125: .down
        case 126: .up
        case 36, 76: .confirm  // 回车、小键盘回车
        default: nil
        }
    }

    func install(_ handle: @escaping @MainActor (Action) -> Void) {
        remove()
        SessionEscape.beginYield()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let action = Self.action(for: event) else { return event }
            MainActor.assumeIsolated { handle(action) }
            return nil  // 接管的键不再往下发
        }
    }

    func remove() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            SessionEscape.endYield()
        }
        monitor = nil
    }
}

/// 下拉单的开合与键盘高亮(照 ZCode 的下拉单)。按键动作都从 apply 进,逻辑可以单独测
struct PermissionMenuState {
    var isOpen = false
    /// 高亮在第几档(按 PermissionMode.allCases 的次序)
    var highlighted = 0

    /// 一个按键动作。回车选中高亮的那一档并收起,返回选中的档;其余动作只动开合或高亮,返回 nil
    mutating func apply(_ action: PermissionMenuKeys.Action) -> PermissionMode? {
        let count = PermissionMode.allCases.count
        switch action {
        case .close: isOpen = false
        case .down: highlighted = (highlighted + 1) % count
        case .up: highlighted = (highlighted + count - 1) % count
        case .confirm:
            isOpen = false
            return PermissionMode.allCases[highlighted]
        }
        return nil
    }
}
