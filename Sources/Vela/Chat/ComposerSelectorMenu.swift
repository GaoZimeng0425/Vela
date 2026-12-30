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
    /// 模型单子的搜索框拿走了键盘焦点:打开前焦点在输入框上的,关掉时还给它
    var refocusInputOnClose = false

    /// 一个按键动作,`count` 是这张单子现在有几行(模型单子连思考强度那一档算一行)。回车收起并返回高亮的那一行;
    /// 上下键只动高亮;Esc 只收起;左右键与 Tab 不动它(怎么用由装键的那里定)。都返回 nil
    mutating func apply(_ action: SelectorMenuKeys.Action, count: Int) -> Int? {
        switch action {
        case .close: open = nil
        case .down: if count > 0 { highlighted = (highlighted + 1) % count }
        case .up: if count > 0 { highlighted = (highlighted + count - 1) % count }
        case .left, .right, .stay: break
        case .confirm:
            open = nil
            return highlighted < count ? highlighted : nil
        }
        return nil
    }
}

/// 模型单子的搜索框会拿走键盘焦点:记下打开前输入框有没有焦点,关掉时照这个还
@MainActor
enum SelectorMenuFocus {
    /// 这扇窗里正在打字的是不是输入框(对话窗口里能打字的只有它)
    static func inputHasFocus(in window: NSWindow?) -> Bool { window?.firstResponder is NSTextView }
}

/// 下拉单开着时接管几个键(照 ZCode 的下拉单):Esc 收起、上下键移动高亮、回车选中。
/// 装的是本应用的事件监视器;权限档的单子不动输入框的焦点,别的键照常放行。
/// 模型的单子(`modelMenu`)多管两个:Tab 不放出搜索框(挪焦点全靠上下键),左右键报给装键的那里(高亮在思考强度上时换档)。
/// 输入法正在组字时(搜索框里打拼音)这些键都不接管:上下键挑候选、回车上屏归输入法。
/// 开着期间让出会话期的 Esc 打断键:它是全局热键,会先把 Esc 截走——菜单收不到,想收菜单的那一下还会打断运行
@MainActor
final class SelectorMenuKeys {
    enum Action { case close, down, up, confirm, left, right, stay }
    private var monitor: Any?

    /// 这个按键对应哪个动作;不是下拉单管的键返回 nil
    nonisolated static func action(for event: NSEvent) -> Action? { action(for: event, modelMenu: false) }

    nonisolated static func action(for event: NSEvent, modelMenu: Bool) -> Action? {
        switch event.keyCode {
        case 53: .close // Esc
        case 125: .down
        case 126: .up
        case 36, 76: .confirm // 回车、小键盘回车
        case 48: modelMenu ? .stay : nil // Tab
        case 123: modelMenu ? .left : nil
        case 124: modelMenu ? .right : nil
        default: nil
        }
    }

    /// 这个人(第一响应者)正在用输入法组字:有标了记号、还没上屏的文字
    nonisolated static func isComposing(_ responder: Any?) -> Bool {
        (responder as? NSTextInputClient)?.hasMarkedText() == true
    }

    /// `handle` 回 false 的键照常放行
    func install(modelMenu: Bool = false, _ handle: @escaping @MainActor (Action) -> Bool) {
        remove()
        SessionEscape.beginYield()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // 输入法正在组字(搜索框里打拼音):上下键挑候选、回车上屏,留给输入法
            if MainActor.assumeIsolated({ Self.isComposing(event.window?.firstResponder) }) { return event }
            guard let action = Self.action(for: event, modelMenu: modelMenu) else { return event }
            let handled = MainActor.assumeIsolated { handle(action) }
            return handled ? nil : event // 接管的键不再往下发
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
    /// 草稿(指点按钮装填态与选中动作经它注入的闭包出去;ADR-0049)。模型单子关掉时把键盘焦点还给它
    var input: ChatInputModel?
    @State private var keys = SelectorMenuKeys()

    /// ZCode 的是 256,它的说明短;这里的档位说明长一些,加宽到两句说明各占一行
    private static let width: CGFloat = 296

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ComposerCardAnchorKey.self) { layer($0) }
            .onChange(of: menu.open) { _, open in
                guard let open else {
                    keys.remove()
                    if menu.refocusInputOnClose {
                        menu.refocusInputOnClose = false
                        input?.focusToken += 1
                    }
                    return
                }
                menu.highlighted = currentRow(of: open)
                // 这一刻搜索框还没出来,焦点还在原先的地方
                menu.refocusInputOnClose = open == .model && SelectorMenuFocus.inputHasFocus(in: NSApp.keyWindow)
                keys.install(modelMenu: open == .model) { handle($0, in: open) }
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
                }
            }
        }
    }

    /// 点中一行:换上并收起
    private func choose(_ row: Int, in selector: ComposerSelector) {
        menu.open = nil
        pick(row, in: selector)
    }

    /// 监视器交来的一个键;回 false 的照常放行
    private func handle(_ action: SelectorMenuKeys.Action, in selector: ComposerSelector) -> Bool {
        switch action {
        case .left, .right:
            // 高亮停在思考强度上才换档;停在模型行上时留给搜索框挪光标
            guard selector == .model, menu.highlighted == rowCount(of: .model) - effortStops, modelInfo?.showsEffort == true else { return false }
            modelInfo?.stepEffort(by: action == .right ? 1 : -1)
            return true
        case .stay:
            return true
        default:
            if let row = menu.apply(action, count: rowCount(of: selector)) { pick(row, in: selector) }
            return true
        }
    }

    /// 模型单子末尾那块思考强度算不算一行
    private var effortStops: Int { modelInfo?.showsEffort == true ? 1 : 0 }

    private func rowCount(of selector: ComposerSelector) -> Int {
        switch selector {
        case .permission: PermissionMode.allCases.count
        case .model: (modelInfo?.rows.count ?? 0) + effortStops
        }
    }

    private func currentRow(of selector: ComposerSelector) -> Int {
        switch selector {
        case .permission: PermissionMode.allCases.firstIndex(of: permissions?.mode ?? .standard) ?? 0
        case .model: modelInfo.flatMap { info in info.rows.firstIndex(where: info.isCurrent) } ?? 0
        }
    }

    private func pick(_ row: Int, in selector: ComposerSelector) {
        switch selector {
        case .permission: permissions?.select(PermissionMode.allCases[row])
        case .model:
            // 回车落在思考强度那一档上:只收起,不换模型
            if let modelInfo, modelInfo.rows.indices.contains(row) { modelInfo.pick(modelInfo.rows[row]) }
        }
    }
}
