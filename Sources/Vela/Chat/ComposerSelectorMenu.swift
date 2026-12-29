import AgentCore
import AppKit
import HotkeyCenter
import Session
import StatusSurface
import SwiftUI

/// 底排下拉单的开合与键盘高亮(照 ZCode 的下拉单)。按键动作都从 apply 进,逻辑可以单独测
struct SelectorMenuState {
    var open: ComposerSelector?
    /// 高亮在第几行
    var highlighted = 0

    /// 一个按键动作,`count` 是这张单子现在有几行。回车收起并返回高亮的那一行;其余动作只动开合或高亮,返回 nil
    mutating func apply(_ action: SelectorMenuKeys.Action, count: Int) -> Int? {
        switch action {
        case .close: open = nil
        case .down: if count > 0 { highlighted = (highlighted + 1) % count }
        case .up: if count > 0 { highlighted = (highlighted + count - 1) % count }
        case .confirm:
            open = nil
            return highlighted < count ? highlighted : nil
        }
        return nil
    }
}

/// 下拉单开着时接管几个键(照 ZCode 的下拉单):Esc 收起、上下键移动高亮、回车选中。
/// 装的是本应用的事件监视器,不动输入框的焦点;别的键照常放行。
/// 开着期间让出会话期的 Esc 打断键:它是全局热键,会先把 Esc 截走——菜单收不到,想收菜单的那一下还会打断运行
@MainActor
final class SelectorMenuKeys {
    enum Action { case close, down, up, confirm }
    private var monitor: Any?

    /// 这个按键对应哪个动作;不是下拉单管的键返回 nil
    nonisolated static func action(for event: NSEvent) -> Action? {
        switch event.keyCode {
        case 53: .close // Esc
        case 125: .down
        case 126: .up
        case 36, 76: .confirm // 回车、小键盘回车
        default: nil
        }
    }

    func install(_ handle: @escaping @MainActor (Action) -> Void) {
        remove()
        SessionEscape.beginYield()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let action = Self.action(for: event) else { return event }
            MainActor.assumeIsolated { handle(action) }
            return nil // 接管的键不再往下发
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

/// 底排的下拉单挂到对话窗口内容上的全部接线:浮层、按键、点窗口里任何别处与窗口不再是 key 时收起。
/// 单子盖在整个窗口内容之上、按输入卡片的位置摆(同命令弹窗);按钮只管开合
struct ComposerSelectorHookup: ViewModifier {
    @Binding var menu: SelectorMenuState
    let permissions: PermissionOptions?
    let modelInfo: ComposerModelInfo?
    /// 草稿(指点按钮装填态与选中动作经它注入的闭包出去;ADR-0049)
    var input: ChatInputModel?
    @State private var keys = SelectorMenuKeys()

    /// ZCode 的是 256,它的说明短;这里的档位说明长一些,加宽到两句说明各占一行
    private static let width: CGFloat = 296

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ComposerCardAnchorKey.self) { layer($0) }
            .onChange(of: menu.open) { _, open in
                guard let open else { return keys.remove() }
                menu.highlighted = currentRow(of: open)
                keys.install { action in
                    if let row = menu.apply(action, count: rowCount(of: open)) { pick(row, in: open) }
                }
            }
            .onDisappear { keys.remove() }
            // 窗口不再是 key(切去了别的应用或别的窗口):收起
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in menu.open = nil }
    }

    @ViewBuilder
    private func layer(_ card: Anchor<CGRect>?) -> some View {
        if let open = menu.open, let card {
            ComposerPopupLayer(card: card, maxWidth: Self.width, onTapOutside: { menu.open = nil }) { maxHeight in
                switch open {
                case .permission:
                    if let permissions {
                        PermissionMenuList(options: permissions, highlighted: $menu.highlighted, maxHeight: maxHeight) { choose($0, in: open) }
                    }
                case .model:
                    if let modelInfo {
                        ModelMenuList(info: modelInfo, highlighted: $menu.highlighted, maxHeight: maxHeight) { choose($0, in: open) }
                    }
                case .pointing:
                    if let input {
                        PointingMenuList(armed: input.armedTool, highlighted: $menu.highlighted, maxHeight: maxHeight) { choose($0, in: open) }
                    }
                }
            }
        }
    }

    /// 点中一行:换上并收起
    private func choose(_ row: Int, in selector: ComposerSelector) {
        menu.open = nil
        pick(row, in: selector)
    }

    private func rowCount(of selector: ComposerSelector) -> Int {
        switch selector {
        case .permission: PermissionMode.allCases.count
        case .model: modelInfo?.rows.count ?? 0
        case .pointing: PointingTool.allCases.count
        }
    }

    private func currentRow(of selector: ComposerSelector) -> Int {
        switch selector {
        case .permission: PermissionMode.allCases.firstIndex(of: permissions?.mode ?? .standard) ?? 0
        case .model: modelInfo.flatMap { info in info.rows.firstIndex(where: info.isCurrent) } ?? 0
        case .pointing: input?.armedTool.flatMap { PointingTool.allCases.firstIndex(of: $0) } ?? 0
        }
    }

    private func pick(_ row: Int, in selector: ComposerSelector) {
        switch selector {
        case .permission: permissions?.select(PermissionMode.allCases[row])
        case .model: if let modelInfo { modelInfo.pick(modelInfo.rows[row]) }
        case .pointing: input?.armTool(PointingTool.allCases[row]) // 再选装填着的那件 = 卸下(状态机在同一路)
        }
    }
}
