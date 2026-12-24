import AppKit
import Observation
import Session
import StatusSurface
import SwiftUI

/// 指点工具栏(ADR-0019 决策 2、3):按住 Agent 键说话时,浮在状态浮窗玻璃卡旁的小条。
/// 两粒胶囊按钮印大数字 1/2,身兼三职——图例(数字就是工具键)、鼠标入口(点一下装填)、
/// 状态灯(装填着的那个亮着)。「每次按住都浮出——做小做淡」:出现不加动画,直接出现、直接收起
/// (DESIGN.md「Motion」;浮出与收起只动窗口,没写动画)。
///
/// 键盘焦点绝不离开用户当前 app(与状态浮窗的 NonActivatingPanel、任务面板的 TaskPanelWindow
/// 同一条坑:NSPanel 即便不激活应用,默认仍能成为 key):
/// - `.nonactivatingPanel` + `.borderless`,子类重写 canBecomeKey / canBecomeMain == false;
/// - `orderFrontRegardless()` 呈现,从不 `makeKey()`。
@MainActor
final class PointingToolbar {
    /// 点了工具栏上的一个工具(装填、换工具、卸下由控制器决定)
    var onTap: (@MainActor (PointingTool) -> Void)?

    /// 界面状态(工具键的图例文字、装填态):面板懒创建后常驻复用(状态浮窗同款,不开新窗),
    /// 这些变化只改模型,SwiftUI 靠观察自己刷新
    let model = PointingToolbarModel()
    /// 面板工厂(注入点):真实现产不夺焦的透明 NSPanel,测试产假面板
    private let makePanel: @MainActor (NSView) -> any ToolbarPaneling
    private var panel: (any ToolbarPaneling)?
    /// 最近一次拿到的玻璃卡位置(屏幕坐标)与那块屏的可用区域:没浮出时先记着,浮出时用它
    private var placement: (card: NSRect, visible: NSRect)?
    /// 会话进行中(begin 与 end 之间):玻璃卡位置还没报来就不浮出,到了才浮出
    private var isBegun = false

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

    /// 按钮的点击经模型转到这里;模型先于面板存在,接线只做一次
    private func relayTap() {
        model.onTap = { [weak self] tool in self?.onTap?(tool) }
    }

    /// 浮出。`keyLabels`:每个工具的工具键显示文字(如「⌥1」),印在悬停提示里。
    /// 收音开始时状态浮窗通常已经摆好、位置已在手上;万一还没报来(还没摆定),
    /// 先不浮出——等第一份卡位置到了再浮出,不在旧位或屏幕原点闪一下
    func begin(keyLabels: [PointingTool: String]) {
        isBegun = true
        model.keyLabels = keyLabels
        guard placement != nil else { return }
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
    }

    /// 摆到状态浮窗的玻璃卡旁边。没浮出时只记下位置,浮出时用它(收音开始时浮窗已经摆好了)
    func layout(beside card: NSRect, in visible: NSRect) {
        placement = (card, visible)
        guard isBegun else { return } // 没浮出:只记下位置
        floatOut(ensurePanel())
    }

    /// 摆位 + 呈现;已在屏上就只挪位,不重复置前
    private func floatOut(_ panel: any ToolbarPaneling) {
        guard let placement else { return }
        panel.setFrame(
            Self.frame(beside: placement.card, in: placement.visible, size: panel.contentSize),
            display: true)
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
    /// 每个工具的工具键显示文字(如「⌥1」),印在悬停提示里;没给的那个括号里不写
    var keyLabels: [PointingTool: String] = [:]
    /// 装填着的工具;nil = 都不亮
    var loaded: PointingTool?
    /// 点了按钮的出口(PointingToolbar 转发给自己的 onTap)
    var onTap: (@MainActor (PointingTool) -> Void)?
}

/// 工具栏的样子(DESIGN.md):两个胶囊按钮横排在一小块玻璃上——数字用 lead 档,
/// 图标用 iconSm 档;装填着的底是 fillActive、字是主色,没装填的底是 fill、
/// 字与图标退到说明文字的灰;装填着的图标换成实心的,不只靠明暗区分。不用琥珀——琥珀只属于声音与放行
struct PointingToolbarView: View {
    let model: PointingToolbarModel

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(PointingTool.allCases, id: \.self) { tool in
                button(for: tool)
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
                Text("\(tool.number)")
                    .font(DesignTokens.Typography.lead)
                // 两种图标叠着占位:窗口大小只在浮出时定,换图标不能让这一条变宽
                ZStack {
                    Image(systemName: Self.icon(for: tool)).opacity(loaded ? 0 : 1)
                    Image(systemName: Self.loadedIcon(for: tool)).opacity(loaded ? 1 : 0)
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
        .accessibilityLabel(Self.name(of: tool))
        .accessibilityAddTraits(loaded ? .isSelected : [])
    }

    private static func name(of tool: PointingTool) -> String {
        switch tool {
        case .pin: "图钉"
        case .lasso: "圈选"
        case .screenshot: "截图"
        }
    }

    /// 圈选用虚线圆圈,不用 `lasso`:那个符号带个小尾巴,像个聊天气泡(2026-12-20 定)
    private static func icon(for tool: PointingTool) -> String {
        switch tool {
        case .pin: "pin"
        case .lasso: "circle.dashed"
        case .screenshot: "camera.viewfinder"
        }
    }

    /// 装填着的样子:实心的那一款(截图那个符号没有实心款,用一样宽、还认得出相机的圆形实心款)
    private static func loadedIcon(for tool: PointingTool) -> String {
        switch tool {
        case .pin: "pin.fill"
        case .lasso: "circle.dashed.inset.filled"
        case .screenshot: "camera.circle.fill"
        }
    }

    /// 悬停提示写清按了会怎样,带上工具键(DESIGN.md「Voice & Content Strategy」:动词短语、半角标点)
    private func help(for tool: PointingTool) -> String {
        let title = Self.name(of: tool) + (model.keyLabels[tool].map { "(\($0))" } ?? "")
        switch tool {
        case .pin: return "\(title):点一个元素,可以连点几个;再点一下卸下"
        case .lasso: return "\(title):围着它画一圈,画完自动卸下"
        case .screenshot: return "\(title):拖一个框截那一块,点一下截整个窗口;截一张自动卸下"
        }
    }
}
