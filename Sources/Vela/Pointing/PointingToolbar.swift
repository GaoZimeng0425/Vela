import AppKit
import Observation
import Session
import StatusSurface
import SwiftUI

/// 指点工具栏(ADR-0019 决策 2、3;两种样子,ADR-0049 第二轮真机反馈):按住 Agent 键说话时,
/// 浮在状态浮窗玻璃卡旁的小条;对话窗口那路是一颗胶囊——窗口收起后浮在原屏底部中央,最右多一粒关闭钮。
/// 胶囊按钮印大数字,身兼三职——图例(数字就是工具键)、鼠标入口(点一下装填)、
/// 状态灯(装填着的那个亮着);装填可连用、可换工具,做完手势不卸(2026-12-29 用户定)。
/// 「每次按住都浮出——做小做淡」:出现不加动画,直接出现、直接收起(DESIGN.md「Motion」)。
///
/// 键盘焦点绝不离开用户当前 app(与状态浮窗的 NonActivatingPanel、任务面板的 TaskPanelWindow
/// 同一条坑:NSPanel 即便不激活应用,默认仍能成为 key):
/// - `.nonactivatingPanel` + `.borderless`,子类重写 canBecomeKey / canBecomeMain == false;
/// - `orderFrontRegardless()` 呈现,从不 `makeKey()`。
@MainActor
final class PointingToolbar {
    /// 点了工具栏上的一个工具(装填、换工具、卸下由控制器决定)
    var onTap: (@MainActor (PointingTool) -> Void)?
    /// 点了关闭钮(对话窗口那路;组装方转回去关胶囊、收窗)
    var onClose: (@MainActor () -> Void)?

    /// 界面状态(工具键的图例文字、装填态、路别):面板懒创建后常驻复用(状态浮窗同款,不开新窗),
    /// 这些变化只改模型,SwiftUI 靠观察自己刷新
    let model = PointingToolbarModel()
    /// 面板工厂(注入点):真实现产不夺焦的透明 NSPanel,测试产假面板
    private let makePanel: @MainActor (NSView) -> any ToolbarPaneling
    private var panel: (any ToolbarPaneling)?
    /// 最近一次拿到的摆法:给它窗口该有的尺寸,回窗口的框(浮出时才算;两种摆法都收在这一层)
    private var placement: ((CGSize) -> NSRect)?
    /// 会话进行中(begin 与 end 之间):位置还没报来就不浮出,到了才浮出
    private var isBegun = false
    /// 设置里开了「用到才显示」:说话那路先收着,装填了工具才浮出
    private var isHeldBack = false
    /// 那个开关存在哪(设置「热键」页写,默认关 = 说话就浮出)
    static let onDemandKey = "vela.pointing.toolbarOnDemand"

    /// 常规入口:真面板
    init() {
        self.makePanel = { contentView in
            RealToolbarPanel(panel: Self.makeRealPanel(contentView: contentView), hosting: contentView)
        }
        relayTap()
    }

    /// 测试入口:注入假面板工厂
    init(makePanel: @escaping @MainActor (NSView) -> any ToolbarPaneling) {
        self.makePanel = makePanel
        relayTap()
    }

    /// 按钮与关闭钮的点击经模型转到这里;模型先于面板存在,接线只做一次
    private func relayTap() {
        model.onTap = { [weak self] tool in self?.onTap?(tool) }
        model.onClose = { [weak self] in self?.onClose?() }
    }

    /// 浮出。`keyLabels`:每个工具的工具键显示文字(如「⌥1」),印在悬停提示里(只有按住说话那路有)。
    /// `mode` 定样子:voice 是状态浮窗旁的小条;chat 是对话窗口那路的胶囊(有关闭钮,提示写各自的一句说明)。
    /// 位置还没报来(还没摆定)先不浮出——等第一份位置到了再浮出,不在旧位或屏幕原点闪一下
    /// `onDemand` 只管说话那路(对话窗口那路的胶囊是挑工具的唯一入口,总要浮)
    func begin(keyLabels: [PointingTool: String], mode: PointingToolbarModel.Mode = .voice, onDemand: Bool = false) {
        isBegun = true
        model.keyLabels = keyLabels
        model.mode = mode
        isHeldBack = onDemand && mode == .voice && model.loaded == nil
        if isHeldBack { panel?.orderOut() }
        guard !isHeldBack, placement != nil else { return }
        floatOut(ensurePanel())
    }

    /// 收起。面板留着,下一场会话复用
    func end() {
        isBegun = false
        panel?.orderOut()
    }

    /// 装填变了:那个工具亮着;nil = 都不亮
    func setLoaded(_ tool: PointingTool?) {
        model.loaded = tool
        guard tool != nil, isHeldBack else { return }
        isHeldBack = false // 浮出来就留到这一场结束,卸下不收——免得一按一松地闪
        if isBegun, placement != nil { floatOut(ensurePanel()) }
    }

    /// 插拔显示器后:浮着的这一条若落在了所有屏之外,挪到第一块屏底部中央
    func screensChanged(visibleFrames: [NSRect]) {
        guard isBegun, !isHeldBack, let panel, let placement, let first = visibleFrames.first else { return }
        let frame = placement(panel.contentSize)
        if !visibleFrames.contains(where: { $0.intersects(frame) }) {
            self.placement = { Self.frame(bottomCenterIn: first, margin: DesignTokens.Spacing.lg, size: $0) }
        }
        floatOut(panel)
    }

    /// 摆到状态浮窗的玻璃卡旁边。没浮出时只记下摆法,浮出时用它(收音开始时浮窗已经摆好了)
    func layout(beside card: NSRect, in visible: NSRect) {
        place { size in Self.frame(beside: card, in: visible, size: size) }
    }

    /// 对话窗口那路的摆法(ADR-0049 第二轮真机反馈):所在屏底部中央,离屏底与状态浮窗同距;
    /// 胶囊开着期间不随鼠标走,窗口那头不用再报
    func layout(bottomCenterIn visible: NSRect, margin: CGFloat) {
        place { size in Self.frame(bottomCenterIn: visible, margin: margin, size: size) }
    }

    /// 记下摆法;浮出着就按新摆法挪位(组装方在浮出前报位置也走这里)
    func place(_ make: @escaping (CGSize) -> NSRect) {
        placement = make
        guard isBegun, !isHeldBack else { return } // 没浮出:只记下摆法
        floatOut(ensurePanel())
    }

    /// 摆位 + 呈现;已在屏上就只挪位,不重复置前
    private func floatOut(_ panel: any ToolbarPaneling) {
        guard let placement else { return }
        panel.setFrame(placement(panel.contentSize), display: true)
        guard !panel.isVisible else { return }
        panel.orderFrontRegardless() // 只置前,不 makeKey、不激活 app
    }

    private func ensurePanel() -> any ToolbarPaneling {
        if let panel { return panel }
        let hosting = PointingToolbarHostingView(rootView: PointingToolbarView(model: model))
        let panel = makePanel(hosting)
        self.panel = panel
        return panel
    }

    // MARK: 摆位

    /// 纯函数:摆在哪。`card` 是玻璃卡的屏幕坐标(AppKit 底左原点,不含投影的出血),
    /// `visible` 是那块屏的可用区域:
    /// 1. 竖直方向与玻璃卡居中,再夹进 `visible`;
    /// 2. 卡的右边放得下(卡右缘 + gap + 宽度 ≤ visible.maxX)→ 放右边;
    /// 3. 否则左边放得下 → 放左边;
    /// 4. 两边都放不下(卡几乎和屏一样宽)→ 贴 `visible` 的右缘,挪到卡的上沿之上,放不下再夹回 `visible`。
    static func frame(beside card: NSRect, in visible: NSRect, size: CGSize,
                      gap: CGFloat = DesignTokens.Spacing.md) -> NSRect {
        // 竖直居中,夹进可用区域(卡贴屏边时工具栏不出屏)
        let centered = card.midY - size.height / 2
        let y = min(max(centered, visible.minY), visible.maxY - size.height)
        if card.maxX + gap + size.width <= visible.maxX {
            return NSRect(x: card.maxX + gap, y: y, width: size.width, height: size.height)
        }
        if card.minX - gap - size.width >= visible.minX {
            return NSRect(x: card.minX - gap - size.width, y: y, width: size.width, height: size.height)
        }
        let x = visible.maxX - size.width
        let above = card.maxY + gap
        let yAbove = min(max(above, visible.minY), visible.maxY - size.height)
        return NSRect(x: x, y: yAbove, width: size.width, height: size.height)
    }

    /// 纯函数:所在屏底部中央,离屏底 `margin`(与状态浮窗的 bottomMargin 同距;ADR-0049 第二轮真机反馈)
    static func frame(bottomCenterIn visible: NSRect, margin: CGFloat, size: CGSize) -> NSRect {
        NSRect(x: visible.midX - size.width / 2, y: visible.minY + margin, width: size.width, height: size.height)
    }

    // MARK: 真面板

    /// 真面板:透明、系统投影、绝不夺焦。配置逐条对齐状态浮窗,差别只在鼠标:整条都要能点
    static func makeRealPanel(contentView: NSView) -> PointingToolbarPanel {
        let panel = PointingToolbarPanel(
            contentRect: NSRect(origin: .zero, size: contentView.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.title = "指点工具栏" // 没有标题栏,名字只给读屏与窗口列表
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 玻璃卡自己不画投影(castsShadow: false):透明窗口由系统跟着卡的轮廓画,
        // 自己再画会被窗口边缘切掉(对话窗口与任务面板同一条结论)
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.isReleasedWhenClosed = false
        panel.contentView = contentView
        panel.orderOut(nil) // 创建即隐藏;浮出时机由会话驱动
        return panel
    }
}

/// 面板能力面:工具栏只依赖此协议;测试注入假面板(与状态浮窗的 SurfacePaneling 同一思路)
@MainActor
protocol ToolbarPaneling: AnyObject {
    /// 内容的理想尺寸(SwiftUI 内容按它定窗口大小;假面板自报)
    var contentSize: CGSize { get }
    var isVisible: Bool { get }
    func setFrame(_ frame: NSRect, display: Bool)
    /// 呈现:只置前,绝不 makeKey
    func orderFrontRegardless()
    func orderOut()
}

/// 真面板的包装:窗口 + 内容宿主(SwiftUI 内容的理想尺寸就是窗口该有的尺寸)
@MainActor
final class RealToolbarPanel: ToolbarPaneling {
    private let panel: PointingToolbarPanel
    private let hosting: NSView

    init(panel: PointingToolbarPanel, hosting: NSView) {
        self.panel = panel
        self.hosting = hosting
    }

    var contentSize: CGSize { hosting.fittingSize }
    var isVisible: Bool { panel.isVisible }
    func setFrame(_ frame: NSRect, display: Bool) { panel.setFrame(frame, display: display) }
    func orderFrontRegardless() { panel.orderFrontRegardless() }
    func orderOut() { panel.orderOut(nil) }
}

/// 指点工具栏的窗口:绝不成为 key / main(与状态浮窗、任务面板同一条坑)
final class PointingToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 不成 key 的窗口第一下点击默认被吞(工具栏要点一下就装填):放行首击
final class PointingToolbarHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 界面

/// 工具栏的界面状态:浮出/收起与装填态只改这里,SwiftUI 靠观察刷新
@MainActor @Observable
final class PointingToolbarModel {
    /// 路别:voice 是按住说话那路的小条(工具键图例、无关闭钮);chat 是对话窗口那路的胶囊
    /// (无图例、最右关闭钮,ADR-0049 第二轮真机反馈)
    enum Mode { case voice, chat }

    /// 每个工具的工具键显示文字(如「⌥1」),印在悬停提示里;没给的那个括号里不写
    var keyLabels: [PointingTool: String] = [:]
    /// 装填着的工具;nil = 都不亮
    var loaded: PointingTool?
    var mode: Mode = .voice
    /// 点了按钮的出口(PointingToolbar 转发给自己的 onTap / onClose)
    var onTap: (@MainActor (PointingTool) -> Void)?
    var onClose: (@MainActor () -> Void)?
}

/// 工具栏的样子(DESIGN.md):几粒胶囊按钮横排在一小块玻璃上——数字用 lead 档,
/// 图标用 iconSm 档;装填着的底是 fillActive、字是主色,没装填的底是 fill、
/// 字与图标退到说明文字的灰;装填着的图标换成实心的,不只靠明暗区分。不用琥珀——琥珀只属于声音与放行。
/// 对话窗口那路的胶囊最右多一粒关闭钮(x,圆钮;ADR-0049 第二轮真机反馈)
struct PointingToolbarView: View {
    let model: PointingToolbarModel

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(PointingTool.selectable, id: \.self) { tool in
                button(for: tool)
            }
            if model.mode == .chat {
                closeButton
            }
        }
        .padding(DesignTokens.Spacing.xs)
        // 浮在桌面上的小卡:第 1 层玻璃面,圆角 xl;投影由窗口的系统投影画,卡自己不画
        .modifier(GlassCard(radius: DesignTokens.Radius.xl, castsShadow: false))
    }

    private func button(for tool: PointingTool) -> some View {
        let loaded = model.loaded == tool
        return Button {
            model.onTap?(tool)
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if model.mode == .voice {
                    Text("\(tool.number)")
                        .font(DesignTokens.Typography.lead)
                }
                // 两种图标叠着占位:窗口大小只在浮出时定,换图标不能让这一条变宽
                ZStack {
                    Image(systemName: tool.icon).opacity(loaded ? 0 : 1)
                    Image(systemName: tool.loadedIcon).opacity(loaded ? 1 : 0)
                }
                .font(DesignTokens.Typography.iconSm)
            }
            .foregroundStyle(loaded ? SurfaceColors.text : SurfaceColors.secondaryText)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
        }
        // 装填态 = 「正选中着」(isOn):悬停高亮常亮,像下拉单开着那样
        .buttonStyle(CapsuleButtonStyle(
            fill: loaded ? SurfaceColors.fillActive : SurfaceColors.fill,
            isOn: loaded))
        .help(help(for: tool))
        .accessibilityLabel(tool.rawValue)
        .accessibilityAddTraits(loaded ? .isSelected : [])
    }

    /// 关闭钮(只有对话窗口那路的胶囊有):结束这次指点,回到对话窗口
    private var closeButton: some View {
        Button {
            model.onClose?()
        } label: {
            Image(systemName: "xmark")
                .font(DesignTokens.Typography.iconSm)
                .foregroundStyle(SurfaceColors.secondaryText)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.sm)
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fill, isOn: false))
        .help("结束指点,回到对话窗口")
        .accessibilityLabel("结束指点,回到对话窗口")
    }

    /// 悬停提示写清按了会怎样(DESIGN.md「Voice & Content Strategy」:动词短语、半角标点)。
    /// 按住说话那路带工具键;对话窗口那路的胶囊写各自的一句说明。装填做完手势不自动卸(2026-12-29 用户定)
    private func help(for tool: PointingTool) -> String {
        let title = tool.rawValue + (model.mode == .voice ? (model.keyLabels[tool].map { "(\($0))" } ?? "") : "")
        if model.mode == .chat {
            return "\(title):\(tool.entryDetail);再点一下卸下"
        }
        switch tool {
        case .pin: return "\(title):点一个元素,可以连点几个;再点一下卸下"
        case .selector: return "\(title):移到哪高亮到哪,点一下选中;滚轮换层级,到顶是整个应用;再点一下卸下"
        case .lasso: return "\(title):围着它画一圈,可以连画几个;再点一下卸下"
        case .screenshot: return "\(title):拖一个框截那一块,点一下截整个窗口,可以连截几张;再点一下卸下"
        case .arrow: return "\(title):从一处按住拖到另一处,说明从哪儿到哪儿;再点一下卸下"
        }
    }
}
