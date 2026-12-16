import Foundation

/// 任务面板的三个开关:开没开、哪种样式、置不置顶。记在 UserDefaults,重启后照旧(开着的话启动时就开)。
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
        isOpen = defaults.bool(forKey: Self.openKey)
        style = defaults.string(forKey: Self.styleKey).flatMap(TaskPanelStyle.init(rawValue:)) ?? .list
        isPinned = defaults.bool(forKey: Self.pinnedKey)
    }

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        defaults.set(open, forKey: Self.openKey)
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
