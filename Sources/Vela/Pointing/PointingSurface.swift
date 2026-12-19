import AppKit
import HotkeyCenter
import Session

/// 覆盖窗 + 工具栏合起来的真实现(ADR-0019 P2):`PointingSurfacing` 的那面。自己不做决定,
/// 手势与点击原样报给控制器,装填与记号原样转给覆盖窗和工具栏
@MainActor
final class PointingSurface: PointingSurfacing {
    var onGesture: (@MainActor (PointingGesture) -> Void)?
    var onGestureBegan: (@MainActor () -> Void)?
    var onToolbarTap: (@MainActor (PointingTool) -> Void)?

    private let overlay = PointingOverlay()
    private let toolbar = PointingToolbar()
    /// 每个工具的工具键显示文字(如「⌥1」),浮出时取一次印进悬停提示
    private let keyLabels: @MainActor () -> [PointingTool: String]

    init(keyLabels: @escaping @MainActor () -> [PointingTool: String]) {
        self.keyLabels = keyLabels
        overlay.onGestureBegan = { [weak self] in self?.onGestureBegan?() }
        overlay.onGesture = { [weak self] gesture in self?.onGesture?(gesture) }
        toolbar.onTap = { [weak self] tool in self?.onToolbarTap?(tool) }
    }

    /// 状态浮窗的玻璃卡摆定了(组装根把 `StatusPanelController.onCardLayout` 接到这里):工具栏跟着挪
    func layout(beside card: NSRect, in visible: NSRect) {
        toolbar.layout(beside: card, in: visible)
    }

    // MARK: - PointingSurfacing

    func begin() {
        toolbar.begin(keyLabels: keyLabels())
        overlay.begin()
    }

    func end() {
        overlay.end()
        toolbar.end()
    }

    func setLoaded(_ tool: PointingTool?) {
        overlay.setLoaded(tool)
        toolbar.setLoaded(tool)
    }

    func show(marker: PointingMarker) {
        overlay.show(marker: marker)
    }

    func cancelGesture() {
        overlay.cancelGesture()
    }
}

/// `PointingKeySourcing` 的真实现:把热键模块的工具键按数字对到指点工具上
@MainActor
final class PointingKeySource: PointingKeySourcing {
    var onDown: (@MainActor (PointingTool) -> Void)?
    var onUp: (@MainActor (PointingTool) -> Void)?
    private var keys: PointingToolKeys?

    /// 每个工具的工具键显示文字(没录的没有)
    var keyLabels: [PointingTool: String] {
        var labels: [PointingTool: String] = [:]
        for key in PointingToolKey.allCases {
            if let tool = PointingTool.keyed(key.number), let label = PointingToolKeys.comboLabel(for: key) {
                labels[tool] = label
            }
        }
        return labels
    }

    func install() {
        guard keys == nil else { return }
        let keys = PointingToolKeys(
            onDown: { [weak self] key in self?.onDown?(Self.tool(key)) },
            onUp: { [weak self] key in self?.onUp?(Self.tool(key)) })
        keys.install()
        self.keys = keys
    }

    func setActive(_ active: Bool) {
        install()
        keys?.setActive(active)
    }

    private static func tool(_ key: PointingToolKey) -> PointingTool {
        PointingTool.keyed(key.number) ?? .pin
    }
}
