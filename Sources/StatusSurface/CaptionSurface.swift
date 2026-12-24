import SwiftUI

/// 浮窗内容模型(单窗多态,CONTEXT.md「状态浮窗」全集:
/// 听写中 / 思考中 / 执行中(可带放行按钮) / 播报中 / 出错)。
/// 宽度稳定策略在这层闭环:实测宽度 → WidthStabilizer → stableMinWidth。
@MainActor @Observable
final class CaptionModel {
    enum Form {
        case dictation
        case thinking
        case executing
        case speaking
        case error
    }

    var form: Form = .dictation
    var text: String = ""
    /// Agent 会话里用户这句话(松手后常驻顶部;听写形态不显示,字幕本身就是它)
    var heard: String?
    /// 执行中的工具调用滚动(工单 07 拍板 #3:最近 3 条,末位最新)
    private(set) var toolLines: [String] = []
    /// 门控放行按钮(executing 且 true 时显示;点击经 actionSink 回传)
    var showGateButtons = false {
        // 卡片形状要变:旧位置作废,新位置量到之前整块可点(不至于按钮点不到)
        didSet { if oldValue != showGateButtons { cardFrame = .zero } }
    }

    var approveAction: (@MainActor () -> Void)?
    var denyAction: (@MainActor () -> Void)?
    /// 「始终允许」这一项(ADR-0025);nil = 这条规则不能始终允许,放行卡上不出这一项
    var alwaysOption: GateAlwaysOption? {
        // 多了、少了范围说明这一行:卡片形状要变,旧位置作废,新位置量到之前整块可点
        didSet { if oldValue?.scope != alwaysOption?.scope { cardFrame = .zero } }
    }

    /// 换行宽度上限(主屏 visibleFrame 宽的 60%,控制器注入)
    var maxWidth: CGFloat = 800
    /// 历史最大文本宽度(防 partial→终稿收缩跳跳闪;会话边界重置)
    private(set) var stableMinWidth: CGFloat = 0
    /// 玻璃卡在宿主里的位置(左上原点;容器 hitTest 只认卡片,卡外出血不拦点击)。不参与渲染,不触发重绘
    @ObservationIgnored var cardFrame: CGRect = .zero

    private var stabilizer = WidthStabilizer()

    /// SwiftUI 侧量到一次实际字幕宽度
    func note(width: CGFloat) {
        stabilizer.note(width)
        stableMinWidth = stabilizer.stableWidth
    }

    /// 执行中滚入一条工具调用(含当前条);超过 3 条丢最旧
    func pushToolLine(_ line: String) {
        toolLines.append(line)
        if toolLines.count > 3 { toolLines.removeFirst(toolLines.count - 3) }
    }

    /// 新一轮会话(idle→活跃形态):清空上一轮残留(含形态),宽度重新积累
    func beginSession(text: String) {
        form = .dictation
        self.text = text
        heard = nil
        showGateButtons = false
        toolLines = []
        stabilizer.reset()
        stableMinWidth = 0
    }

    /// 换屏:按新屏设宽度上限;已积累的宽度下限超过新上限就重新积累(宽屏 → 窄屏不撑出卡片)。
    func fit(maxWidth: CGFloat) {
        self.maxWidth = maxWidth
        guard stableMinWidth > maxWidth else { return }
        stabilizer.reset()
        stableMinWidth = 0
    }

    /// 淡出收尾:清场
    func endSession() {
        form = .dictation
        text = ""
        heard = nil
        showGateButtons = false
        toolLines = []
        approveAction = nil
        denyAction = nil
        alwaysOption = nil
        stabilizer.reset()
        stableMinWidth = 0
    }
}

// MARK: - 浮窗视图

/// 玻璃气泡:状态图标 + 文案(执行中为工具滚动列表),放行按钮收进同一张卡。
struct CaptionSurfaceView: View {
    let model: CaptionModel

    /// 卡内左右留白(沿用旧版口径)
    private static let innerPad: CGFloat = 22
    /// 卡外阴影画布(窗口按内容理想尺寸建,投影需要自己的出血)。影子伸到两倍半径才淡没,又整个下移了一截,四边不对称;
    /// 只留一倍半径的话,窗口边上还剩一成多,被切成一条直边
    static let bleed = EdgeInsets(top: GlassCard.shadowRadius * 2 - GlassCard.shadowOffsetY, leading: GlassCard.shadowRadius * 2,
                                  bottom: GlassCard.shadowRadius * 2 + GlassCard.shadowOffsetY, trailing: GlassCard.shadowRadius * 2)
    /// 底部出血比原四边对称口径(24)多出的部分:窗口相应下移,卡片在屏上的位置不变
    static let bottomBleedGrowth: CGFloat = bleed.bottom - 24
    /// 卡内文案的换行上限(总宽 - 两侧出血 - 两侧内边距)
    private var wrapMax: CGFloat { model.maxWidth - Self.innerPad * 2 - Self.bleed.leading - Self.bleed.trailing }

    var body: some View {
        VStack(spacing: 12) {
            if let heard = model.heard, !heard.isEmpty, model.form != .dictation {
                Text("你说:「\(heard)」")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            if model.showGateButtons {
                GateCard(model: model)
            } else {
                bubbleContent
            }
        }
        .modifier(WrapWithin(maxWidth: wrapMax))
        .padding(.horizontal, Self.innerPad)
        .padding(.vertical, model.showGateButtons ? 14 : 15)
        // 放行卡与其余形态是同一种玻璃:要你确认靠琥珀色的「待放行」徽标与那排按钮,不靠换底色(ADR-0027)。
        // 圆角与 StatusPanelController 给容器划的点击区域是同一个令牌,改一起改
        .modifier(GlassCard(radius: DesignTokens.Radius.xl))
        // 报卡片位置给容器做点击区域;换出/撤掉放行按钮时重建读取器,置零后哪怕位置没变也重新量一次
        .background(CardFrameReader(model: model).id(model.showGateButtons))
        .padding(Self.bleed) // 出血:投影画布,窗口尺寸含它(尺寸回归测试按整树断言)
        .frame(maxWidth: model.maxWidth)
        .background(WidthReader(model: model)) // 量换行后的实际宽度
        .frame(minWidth: model.stableMinWidth) // 历史最大宽:终稿变短也不收缩
        .coordinateSpace(.named(Self.rootSpace))
    }

    /// 整棵视图的坐标系(= 宿主 bounds,左上原点)
    static let rootSpace = "captionRoot"

    // MARK: 常规形态(居中字幕)

    @ViewBuilder
    private var bubbleContent: some View {
        switch model.form {
        case .executing:
            ToolRoll(lines: model.toolLines.isEmpty ? [model.text] : model.toolLines)
        case .dictation:
            HStack(spacing: 10) {
                StateIcon(form: model.form, gatePending: model.showGateButtons)
                model.text.isEmpty ? caption("正在听…", color: SurfaceColors.secondaryText) : caption(model.text)
            }
            .multilineTextAlignment(.center)
        case .thinking:
            HStack(spacing: 10) {
                StateIcon(form: model.form, gatePending: model.showGateButtons)
                caption(model.text.isEmpty ? "思考中…" : model.text)
            }
            .multilineTextAlignment(.center)
        case .speaking:
            HStack(spacing: 10) {
                StateIcon(form: model.form, gatePending: model.showGateButtons)
                caption(model.text)
            }
            .multilineTextAlignment(.center)
        case .error:
            HStack(spacing: 10) {
                StateIcon(form: model.form, gatePending: model.showGateButtons)
                caption(model.text)
            }
            .multilineTextAlignment(.center)
        }
    }

    /// 主文案排版(lead,16 中等;浮窗只作一句话提示,完整内容看对话窗口——ADR-0021;状态语义由图标与颜色承担,文案恒是主色)
    private func caption(_ text: String, color: Color = SurfaceColors.text) -> some View {
        Text(text)
            .font(DesignTokens.Typography.lead)
            .lineSpacing(5)
            .foregroundStyle(color)
    }
}

// MARK: - 状态图标(SF Symbols + 纯渲染层动画:不碰布局,保尺寸回归)

private struct StateIcon: View {
    let form: CaptionModel.Form
    let gatePending: Bool
    // 系统开了「减少动态效果」:符号动画停,只留静态的图标(DESIGN.md「动效」)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch form {
        case .dictation:
            // 琥珀声纹逐条跳动:录音进行中的活性。声纹视觉重,吃 iconLg 那一档;其余图标 iconMd
            Image(systemName: "waveform")
                .font(DesignTokens.Typography.iconLg)
                .frame(width: 26) // 定宽:换形态时文字不横跳
                .foregroundStyle(SurfaceColors.amber)
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating, isActive: !reduceMotion)
        case .thinking:
            Image(systemName: "sparkles")
                .font(DesignTokens.Typography.iconLg)
                .frame(width: 26)
                .foregroundStyle(SurfaceColors.amber)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
        case .executing:
            Image(systemName: gatePending ? "hand.raised.fill" : "gearshape.fill")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(gatePending ? SurfaceColors.amber : SurfaceColors.text)
                .symbolEffect(.breathe, options: .repeating, isActive: !gatePending && !reduceMotion)
        case .speaking:
            Image(systemName: "speaker.wave.2.fill")
                .font(DesignTokens.Typography.iconMd)
                .frame(width: 26)
                .foregroundStyle(SurfaceColors.text)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(DesignTokens.Typography.iconMd)
                .frame(width: 26)
                .foregroundStyle(SurfaceColors.red)
        }
    }
}

// MARK: - 执行中:工具滚动列表(最近 3 条,正在执行的那条最显眼)

private struct ToolRoll: View {
    let lines: [String]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StateIcon(form: .executing, gatePending: false)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    let isCurrent = index == lines.count - 1
                    Text(line)
                        // 正在执行的那一条靠字重区分(bodyStrong),旧的两条退到说明文字的灰
                        .font(isCurrent ? DesignTokens.Typography.bodyStrong : DesignTokens.Typography.body)
                        .foregroundStyle(isCurrent ? SurfaceColors.text : SurfaceColors.secondaryText)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .transition(.opacity)
                }
            }
            .stateChangeAnimation(value: lines)
        }
    }
}

// MARK: - 门控放行卡(与字幕同一张卡:待放行徽标 + 问的话与命令 + 按钮)

/// 放行卡与其余形态同一张玻璃(ADR-0027):要你确认靠琥珀色的「待放行」徽标、举手的图标与那排按钮,不靠换底色;
/// 命令放进带填充的圆角块。问的话与命令、范围说明、一排按钮是两处共用的零件
/// (GateCardParts.swift):对话窗口里盖住输入卡片的审批卡、任务面板里的放行条用同一套,小一号
private struct GateCard: View {
    let model: CaptionModel

    var body: some View {
        VStack(alignment: .leading, spacing: GateCardSize.regular.rowSpacing) {
            pendingBadge
            GateReasonText(GateReason(model.text))
            Rectangle()
                .fill(SurfaceColors.edge)
                .frame(height: 1)
            // 点之前说清「始终允许」管多大范围:浮窗上显示的是整条命令,记住的可能只是命令头
            if let option = model.alwaysOption {
                GateScopeText(option.scope)
            }
            GateButtons(
                size: .regular, shortcuts: true,
                deny: { model.denyAction?() },
                alwaysAllow: model.alwaysOption.map { option in { option.choose() } },
                approve: { model.approveAction?() })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var pendingBadge: some View {
        Label {
            Text("待放行").foregroundStyle(SurfaceColors.text)
        } icon: {
            Image(systemName: "hand.raised.fill").foregroundStyle(SurfaceColors.amber)
        }
        .font(DesignTokens.Typography.label)
        .frame(height: 15) // 定高,理由同按钮
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(Capsule().fill(SurfaceColors.amberTint))
    }
}

// MARK: - 尺寸机制(与旧版逐字节同构,勿动)

/// 宿主按理想尺寸布局(sizingOptions = .intrinsicContentSize),理想尺寸提议里没有宽度:
/// 外层 `.frame(maxWidth:)` 只会把单行理想宽裁窄,文字仍按一行算高、尾部省略号
/// (放行面板里整条命令就这样看不到)。这里显式给子视图提议「min(单行宽, 上限)」再算高。
private struct WrapWithin: ViewModifier {
    let maxWidth: CGFloat

    func body(content: Content) -> some View {
        WrapLayout(maxWidth: maxWidth) { content }
    }
}

private struct WrapLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = min(child.sizeThatFits(.unspecified).width, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// 透明背景度量器:上报宿主实际布局宽度(在 minWidth 生效点之内,避免反馈环)。
private struct WidthReader: View {
    let model: CaptionModel

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { model.note(width: geo.size.width) }
                .onChange(of: geo.size.width) { _, new in model.note(width: new) }
        }
    }
}

/// 把玻璃卡在宿主坐标系里的位置写进模型(布局变了跟着更新)
private struct CardFrameReader: View {
    let model: CaptionModel

    var body: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .named(CaptionSurfaceView.rootSpace))
            Color.clear
                .onAppear { model.cardFrame = frame }
                .onChange(of: frame) { _, new in model.cardFrame = new }
        }
    }
}
