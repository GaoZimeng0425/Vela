import AppKit
import HotkeyCenter
import ScreenContext
import Session

/// 覆盖窗 + 工具栏合起来的真实现(ADR-0019 P2):`PointingSurfacing` 的那面。自己不做决定,
/// 手势与点击原样报给控制器,装填与记号原样转给覆盖窗和工具栏。
/// 工具栏的摆法两处来报(ADR-0049):状态浮窗与对话窗口各记一份,工具栏只认
/// 「装填态归哪一批」的那一方的摆法(批的锚由开批选项带来);胶囊开着期间不随窗口挪
@MainActor
final class PointingSurface: PointingSurfacing {
    var onGesture: (@MainActor (PointingGesture) -> Void)?
    var onGestureBegan: (@MainActor () -> Void)?
    var onToolbarTap: (@MainActor (PointingTool) -> Void)?
    /// 点了胶囊的关闭钮(对话窗口那路;组装方经控制器转回去关胶囊、收窗)
    var onCapsuleClose: (@MainActor () -> Void)?
    /// 点了某处记号右上角的 x(ADR-0049 第三轮真机反馈):原样报给控制器
    var onMarkerRemove: (@MainActor (_ owner: UInt64, _ ordinal: Int) -> Void)?
    /// 选择器悬停的读链口(ADR-0050;组装根注入):转给覆盖窗,每层的内容视图拿去在后台线程读
    var hoverProbe: (@Sendable (CGPoint) -> ProbedChain?)? {
        didSet { overlay.hoverProbe = hoverProbe }
    }

    private let overlay = PointingOverlay()
    private let toolbar: PointingToolbar
    /// 每个工具的工具键显示文字(如「⌥1」),浮出时取一次印进悬停提示
    private let keyLabels: @MainActor () -> [PointingTool: String]
    /// 两个锚各自最近一次报来的摆法(给窗口尺寸,回窗口的框):谁 owns 装填态用谁的
    private var placements: [PointingToolbarAnchor: (CGSize) -> NSRect] = [:]
    /// 工具栏此刻跟谁(装填态归哪一批,开批时记下)
    private var anchor: PointingToolbarAnchor = .statusPanel
    /// 插拔显示器的订阅(本对象活到退出,不撤)
    private var screenObserver: (any NSObjectProtocol)?

    /// 常规入口;测试注入假面板的工具栏
    init(keyLabels: @escaping @MainActor () -> [PointingTool: String],
         makeToolbar: @MainActor () -> PointingToolbar = { PointingToolbar() }) {
        self.keyLabels = keyLabels
        self.toolbar = makeToolbar()
        overlay.onGestureBegan = { [weak self] in self?.onGestureBegan?() }
        overlay.onGesture = { [weak self] gesture in self?.onGesture?(gesture) }
        overlay.onMarkerRemove = { [weak self] owner, ordinal in self?.onMarkerRemove?(owner, ordinal) }
        toolbar.onTap = { [weak self] tool in self?.onToolbarTap?(tool) }
        toolbar.onClose = { [weak self] in self?.onCapsuleClose?() }
        // 插拔显示器、改分辨率:覆盖窗跟着补收,浮在没了的那块屏上的胶囊挪回来
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
    }

    private func screensChanged() {
        overlay.screensChanged()
        toolbar.screensChanged(visibleFrames: NSScreen.screens.map(\.visibleFrame))
    }

    /// 按路别浮出工具栏(说话那路受「用到才显示」开关管)
    private func beginToolbar(_ anchor: PointingToolbarAnchor) {
        toolbar.begin(keyLabels: keyLabels(), mode: mode(of: anchor),
                      onDemand: UserDefaults.standard.bool(forKey: PointingToolbar.onDemandKey))
    }

    /// 状态浮窗那路报来玻璃卡位置(组装根把 `StatusPanelController.onCardLayout` 接到这里):
    /// 记在它名下;工具栏正跟着它才挪(别把别人的拉走)
    func layout(beside card: NSRect, in visible: NSRect, from source: PointingToolbarAnchor) {
        setPlacement(for: source) { size in PointingToolbar.frame(beside: card, in: visible, size: size) }
    }

    /// 对话窗口那路报来胶囊的摆法(ADR-0049 第二轮真机反馈,组装根把 `ChatWindowController.capsulePlacer`
    /// 接到这里):窗口收起前所在屏的底部中央,离屏底与状态浮窗同距
    func layoutCapsule(bottomCenterIn visible: NSRect, margin: CGFloat) {
        setPlacement(for: .chatWindow) { size in PointingToolbar.frame(bottomCenterIn: visible, margin: margin, size: size) }
    }

    /// 记下某一方的摆法;工具栏正跟着它才挪
    private func setPlacement(for source: PointingToolbarAnchor, _ make: @escaping (CGSize) -> NSRect) {
        placements[source] = make
        guard source == anchor else { return } // 不归它:只记账,不拉走工具栏
        toolbar.place(make)
    }

    /// 按锚取路别(胶囊的样子跟批走)
    private func mode(of anchor: PointingToolbarAnchor) -> PointingToolbarModel.Mode {
        anchor == .chatWindow ? .chat : .voice
    }

    // MARK: - PointingSurfacing

    /// 开一批:覆盖窗恒建(照现有规则清屏上的记号与笔迹);工具栏按选项浮出,浮出就摆到这一批的锚旁
    /// (锚的摆法还没报来就先不挪,报来了 `setPlacement` 会挪)
    func begin(_ options: PointingBatchOptions) {
        anchor = options.toolbarAnchor
        if options.showsToolbar {
            beginToolbar(options.toolbarAnchor)
            if let placement = placements[options.toolbarAnchor] {
                toolbar.place(placement)
            }
        } else {
            toolbar.end()
        }
        overlay.begin(owner: options.owner)
    }

    /// 同一批接手装填态(ADR-0049):不动覆盖窗(记号、笔迹都是这一批的),工具栏跟到这一批的锚旁
    func retakeArm(_ options: PointingBatchOptions) {
        anchor = options.toolbarAnchor
        if options.showsToolbar {
            beginToolbar(options.toolbarAnchor)
            if let placement = placements[options.toolbarAnchor] {
                toolbar.place(placement)
            }
        } else {
            toolbar.end()
        }
    }

    /// 一批收尾:清它这一批的记号与笔迹(窗与工具栏不在这动)
    func end(owner: UInt64) {
        overlay.end(owner: owner)
    }

    /// 收起工具栏(装填态随批收走,或对话窗口那路关了胶囊)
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
        PointingTool.keyed(key.number) ?? .selector
    }
}
