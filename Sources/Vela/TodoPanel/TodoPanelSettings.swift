import Foundation

/// 待办面板的两个开关:开没开、置不置顶。记在 UserDefaults,重启后照旧(开着的话启动时就开);
/// 摆在哪靠窗口的 autosave 名,不另存(ADR-0056 第 3 条)。
/// **默认关**:没存过设置不自动开——装机后行为不变(与 ADR-0054 第 6 条同一原则;任务面板默认开
/// 是因为派出任务就该有地方看,待办面板没有待办时开着只是空表)
@MainActor
final class TodoPanelSettings: ObservableObject {
    static let openKey = "vela.todoPanel.open"
    static let pinnedKey = "vela.todoPanel.pinned"

    @Published private(set) var isOpen: Bool
    @Published private(set) var isPinned: Bool
    /// 变了叫一声(控制器据此开关窗口、改层级)
    var onChange: (@MainActor () -> Void)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isOpen = defaults.object(forKey: Self.openKey) as? Bool ?? false
        isPinned = defaults.bool(forKey: Self.pinnedKey)
    }

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        defaults.set(open, forKey: Self.openKey)
        onChange?()
    }

    /// 热键与对话窗口的待办胶囊共用的开关:按下即开 / 关
    func toggleOpen() { setOpen(!isOpen) }

    func togglePin() {
        isPinned.toggle()
        defaults.set(isPinned, forKey: Self.pinnedKey)
        onChange?()
    }
}
