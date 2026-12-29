import AppKit
import HotkeyCenter
import Session

/// 覆盖窗 + 工具栏合起来的真实现(ADR-0019 P2):`PointingSurfacing` 的那面。自己不做决定,
/// 手势与点击原样报给控制器,装填与记号原样转给覆盖窗和工具栏。
/// 工具栏的位置两处来报(ADR-0049 真机反馈):状态浮窗与对话窗口各记一份,
/// 工具栏只认「装填态归哪一批」的那一方的位置(批的锚由开批选项带来)
@MainActor
final class PointingSurface: PointingSurfacing {
    var onGesture: (@MainActor (PointingGesture) -> Void)?
    var onGestureBegan: (@MainActor () -> Void)?
    var onToolbarTap: (@MainActor (PointingTool) -> Void)?
    var onSelectionRemove: (@MainActor (Int) -> Void)?

    private let overlay = PointingOverlay()
    private let toolbar: PointingToolbar
    /// 每个工具的工具键显示文字(如「⌥1」),浮出时取一次印进悬停提示
    private let keyLabels: @MainActor () -> [PointingTool: String]
    /// 两个锚各自最近一次报来的位置(屏幕坐标与那块屏的可用区域):谁 owns 装填态用谁的
    private var placements: [PointingToolbarAnchor: (card: NSRect, visible: NSRect)] = [:]
    /// 工具栏此刻跟谁(装填态归哪一批,开批时记下)
    private var anchor: PointingToolbarAnchor = .statusPanel

    /// 常规入口;测试注入假面板的工具栏
    init(keyLabels: @escaping @MainActor () -> [PointingTool: String],
         makeToolbar: @MainActor () -> PointingToolbar = { PointingToolbar() }) {
        self.keyLabels = keyLabels
        self.toolbar = makeToolbar()
        overlay.onGestureBegan = { [weak self] in self?.onGestureBegan?() }
        overlay.onGesture = { [weak self] gesture in self?.onGesture?(gesture) }
        toolbar.onTap = { [weak self] tool in self?.onToolbarTap?(tool) }
        toolbar.onRemove = { [weak self] ordinal in self?.onSelectionRemove?(ordinal) }
    }

    /// 某一方报来自己的位置:记在那一方名下;工具栏正跟着它才挪(别把别人的拉走)。
    /// 状态浮窗的玻璃卡摆定了(组装根把 `StatusPanelController.onCardLayout` 接到这里)、
    /// 对话窗口开批、挪窗、改尺寸(组装根把 `ChatWindowController.reportToolbarLayout` 接到这里)
    func layout(beside card: NSRect, in visible: NSRect, from source: PointingToolbarAnchor) {
        placements[source] = (card, visible)
        guard source == anchor else { return } // 不归它:只记账,不拉走工具栏
        toolbar.layout(beside: card, in: visible)
    }

    // MARK: - PointingSurfacing

    /// 开一批:覆盖窗恒建(照现有规则清屏上的记号与笔迹);工具栏按选项浮出,浮出就摆到这一批的锚旁
    /// (锚的位置还没报来就先不挪,报来了 `layout` 会挪)
    func begin(_ options: PointingBatchOptions) {
        anchor = options.toolbarAnchor
        if options.showsToolbar {
            toolbar.begin(keyLabels: keyLabels())
            if let placement = placements[options.toolbarAnchor] {
                toolbar.layout(beside: placement.card, in: placement.visible)
            }
        } else {
            toolbar.end()
        }
        overlay.begin(owner: options.owner)
    }

    /// 同一批接手装填态(ADR-0049):不动覆盖窗(记号、笔迹都是这一批的),工具栏挪到这一批的锚旁
    func retakeArm(_ options: PointingBatchOptions) {
        anchor = options.toolbarAnchor
        if options.showsToolbar {
            toolbar.begin(keyLabels: keyLabels())
            if let placement = placements[options.toolbarAnchor] {
                toolbar.layout(beside: placement.card, in: placement.visible)
            }
        } else {
            toolbar.end()
        }
    }

    /// 一批收尾:清它这一批的记号与笔迹(窗与工具栏不在这动)
    func end(owner: UInt64) {
        overlay.end(owner: owner)
    }

    /// 收起工具栏(装填态随批收走)
    func endToolbar() {
        toolbar.end()
    }

    /// 全收:覆盖窗收走、工具栏收起
    func endAll() {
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

    func remove(_ ordinal: Int) {
        overlay.remove(ordinal)
    }

    func showSelected(_ items: [PointingSelectionItem]) {
        toolbar.showSelected(items)
    }

    func raiseToolbar() {
        toolbar.refront()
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
