import SwiftUI

// MARK: - 放行卡的零件(浮窗的放行卡、对话窗口里盖住输入卡片的审批卡、任务面板里任务卡的放行条共用)

/// 放行卡的两个号:状态浮窗上是常规号,对话窗口的审批卡与任务面板的任务卡上小一号。字号吃 DESIGN.md 的刻度(问的话 body、
/// 命令 mono、范围说明与按钮 label),留白、行距、定高只在这里定
public enum GateCardSize: Sendable {
    case regular
    case compact

    /// 命令块的行距
    var commandLineSpacing: CGFloat { self == .regular ? 3 : 2 }
    /// 命令块四边的留白
    var blockInset: CGFloat { self == .regular ? 10 : 8 }
    /// 命令块最高露出多少行,再长的在块里滚(外面给的地方更矮就跟着更矮,见 HeightLimit)。留半行:末行露出半截,看得出下面还有
    private static let commandVisibleLines: CGFloat = 12.5
    /// 命令块的高度上限:上边的留白,加露出的行数乘「一行字高加行距」。下边的留白不算进去:它在内容末尾,
    /// 要滚到底才看得见,算进来末行就整行露出、看不出下面还有。取整点,理由同按钮的定高;SF Mono 的行高约是字号的 1.2 倍
    var commandBlockMaxHeight: CGFloat {
        let line = (DesignTokens.Typography.monoSize * 1.2).rounded(.up) + commandLineSpacing
        return blockInset + (Self.commandVisibleLines * line).rounded()
    }

    /// 问的话、命令块、范围说明、按钮各行之间的间距;几处都按它排成一列
    public var rowSpacing: CGFloat { self == .regular ? 12 : 8 }
    /// 按钮里图标与文字这一行的定高(取整点:浮窗按内容的理想尺寸建窗、窗口尺寸取整,
    /// 内容高度带上零碎的小数时窗口和内容就对不上;图标在某些字号下带小数,行高跟着带小数)
    var buttonLabelHeight: CGFloat { self == .regular ? 16 : 15 }
    var buttonHorizontalInset: CGFloat { self == .regular ? 14 : 10 }
    var buttonVerticalInset: CGFloat { self == .regular ? 7 : 4 }
}

/// 放行理由给人看时的两段:问的话,与要执行的命令。只有跑脚本的放行带命令,规则表写成「问的话 + 换行 + 命令」
/// (见 AgentCore 的 GateChain.swift);其余几类都是一句问话。几处共用这一份拆法
public struct GateReason: Equatable {
    public let question: String
    /// 这次放行没有命令时是 nil
    public let command: String?

    public init(_ reason: String) {
        let lines = reason.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        question = String(lines.first ?? "")
        let rest = lines.count > 1 ? String(lines[1]) : ""
        command = rest.isEmpty ? nil : rest
    }
}

/// 问的话 + 命令块:问的话用常规字,命令用等宽字放进浅色圆角块。命令完整显示、不截断。
/// 外面给的地方不够高时(审批卡长到了窗口顶)命令块跟着缩短、在块里滚;它要整块放进卡里,外面不再套滚动:
/// 同方向套两层滚轮归谁说不准(苹果规范「Scroll views」)
public struct GateReasonText: View {
    public let reason: GateReason
    public var size: GateCardSize = .regular

    public init(_ reason: GateReason, size: GateCardSize = .regular) {
        self.reason = reason
        self.size = size
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: size.rowSpacing) {
            ScrollWhenTall {
                Text(reason.question)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let command = reason.command {
                CommandBlock(command: command, size: size)
            }
        }
    }
}

/// 命令块:高过上限(`commandBlockMaxHeight`)就在块里滚,卡片不再长高,按钮始终在卡内看得见
private struct CommandBlock: View {
    let command: String
    let size: GateCardSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        HeightLimit(limit: size.commandBlockMaxHeight) {
            // 换了一条命令就从头显示:不然滚动位置留在上一条那儿,一眼看到的是新命令的中段
            ScrollWhenTall { text }.id(command)
        }
        .background(shape.fill(SurfaceColors.fillHover))
        .clipShape(shape)
    }

    private var text: some View {
        Text(command)
            .font(DesignTokens.Typography.mono)
            .lineSpacing(size.commandLineSpacing)
            .foregroundStyle(.primary)
            .textSelection(.enabled)
            .padding(size.blockInset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 放得下就照原样排,放不下才在里面滚
private struct ScrollWhenTall<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView(.vertical) { content }
                .scrollFade()
                // 滚动条平时是藏着的:一出来先闪一下,告诉人下面还有
                .scrollIndicatorsFlash(onAppear: true)
        }
    }
}

/// 向里面提议的高最多是 `limit`,外面给的更矮就用外面的。浮窗按内容的理想尺寸布局,根本不提议高度,
/// `.frame(maxHeight:)` 在那里只裁外框:里面仍按不限高选了不滚的那一份
private struct HeightLimit: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(offered(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: offered(proposal).height))
    }

    private func offered(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width, height: min(limit, proposal.height ?? .infinity))
    }
}

/// 记多大范围,点之前看得到(ADR-0025),一种一行,次序同按钮;两种都没有就什么都不画。整句显示、不截断:范围看不全就不该点。
/// 字号几处同吃 caption 一档,不随卡的大小变;点之前必须看清,所以用主色,主次靠字号分
public struct GateScopeText: View {
    public let conversation: String?
    public let always: String?

    public init(conversation: String?, always: String?) {
        self.conversation = conversation
        self.always = always
    }

    public var body: some View {
        if conversation != nil || always != nil {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                if let always {
                    line(Self.alwaysLine(always))
                }
                if let conversation {
                    line(Self.conversationLine(conversation))
                }
            }
        }
    }

    /// 两句范围说明的整句写法;手机上的卡也用(随卡整句下发,手机原样显示)
    public nonisolated static func alwaysLine(_ scope: String) -> String { "「始终允许」会记住:\(scope)" }
    public nonisolated static func conversationLine(_ scope: String) -> String {
        "「本次一直同意」会记到这场对话结束:\(scope)"
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
