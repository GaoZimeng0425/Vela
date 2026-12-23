import Foundation

/// 任务面板的三个开关:开没开、哪种样式、置不置顶。记在 UserDefaults,重启后照旧(开着的话启动时就开)。
/// 没存过的默认开着、样式是浮窗:派出一件任务就有一扇小窗写它在做什么,没有任务时什么窗也不出(ADR-0024 4.7 第 7 条)
@MainActor
final class TaskPanelSettings: ObservableObject {
    static let openKey = "vela.taskPanel.open"
    static let styleKey = "vela.taskPanel.style"
    static let pinnedKey = "vela.taskPanel.pinned"

    @Published private(set) var isOpen: Bool
    @Published private(set) var style: TaskPanelStyle
    @Published private(set) var isPinned: Bool
    /// 变了叫一声(窗口控制器据此开关窗口、换样式、改层级)
    var onChange: (@MainActor () -> Void)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let savedOpen = defaults.object(forKey: Self.openKey) as? Bool
        isOpen = savedOpen ?? true
        // 存过开关、没存过样式的是改默认值之前的用户:那时的默认是列表,照旧
        style = defaults.string(forKey: Self.styleKey).flatMap(TaskPanelStyle.init(rawValue:)) ?? (savedOpen == nil ? .floating : .list)
        isPinned = defaults.bool(forKey: Self.pinnedKey)
    }

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        defaults.set(open, forKey: Self.openKey)
        // 样式一起存:只存开关的话,下次启动会被当成改默认值之前的用户,浮窗变成列表
        defaults.set(style.rawValue, forKey: Self.styleKey)
        onChange?()
    }

    func setStyle(_ newStyle: TaskPanelStyle) {
        guard newStyle != style else { return }
        style = newStyle
        defaults.set(newStyle.rawValue, forKey: Self.styleKey)
        onChange?()
    }

    func togglePin() {
        isPinned.toggle()
        defaults.set(isPinned, forKey: Self.pinnedKey)
        onChange?()
    }
}
