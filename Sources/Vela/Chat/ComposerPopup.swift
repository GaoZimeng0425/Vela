import StatusSurface
import SwiftUI

/// 从输入卡片弹出的下拉单(命令弹窗含旧对话列表、权限档与模型的下拉单)共用的尺寸:外壳、位置、行都从这里取,只差内容
enum ComposerPopup {
    /// 外壳到行的内缩
    static let inset = DesignTokens.Spacing.sm
    /// 行高亮的圆角:与外壳同心(外壳的圆角减去内缩)
    static let rowRadius = RaisedGlassCard.radius - inset
    /// 弹窗底边与输入卡片顶边之间的空
    static let gap = DesignTokens.Spacing.sm
    /// 行的左右内边距:加上内缩正好是输入卡片的内边距,行里的字与卡片里的控件左缘对齐
    static let rowSideInset = ChatStyle.composerInset - inset
    /// 行的上下内边距
    static let rowVerticalInset = DesignTokens.Spacing.sm
    /// 行里图标与文字、名称与说明之间的空
    static let rowSpacing = DesignTokens.Spacing.md
    /// 行里说明小字的颜色:与名称同为一级色,主次靠字号分(10 对 13)。说明文字的颜色压在高亮的那一行上,深色下不到 4.5 比 1
    static let detailColor = SurfaceColors.text
    /// 弹窗最高多高(约 7 行),再多就滚动;DESIGN.md 没给这处的数,按 ZCode 面板的高度定
    static let maxHeight: CGFloat = 280

    /// 输入卡片的顶边在 `cardTop` 时弹窗最多多高:窗口矮、草稿长时跟着收,离窗口顶边留的空与卡片离窗口边的一样
    static func room(above cardTop: CGFloat) -> CGFloat {
        min(maxHeight, max(0, cardTop - gap - ChatStyle.composerMargin))
    }
}

/// 弹窗的外壳:与输入卡片同一张玻璃、同一个圆角;内容高过 `maxHeight` 就在里面滚,`selection` 移到的那行自己滚进可见区。
/// 头尾可以各钉一块不滚的(`header`、`footer`,模型的那张用):它们的高从滚动区的份额里扣,只有中间的行滚
struct ComposerPopupShell<Selection: Hashable, Header: View, Rows: View, Footer: View>: View {
    let selection: Selection?
    let maxHeight: CGFloat
    /// 指针正指着的那一行:跟着指针走的选中不滚(那一行就在指针下面,一滚指针又落到下一行,停不下来)
    let pointed: PointedRow<Selection>
    @ViewBuilder let header: () -> Header
    @ViewBuilder let rows: () -> Rows
    @ViewBuilder let footer: () -> Footer

    init(selection: Selection?, maxHeight: CGFloat, pointed: PointedRow<Selection>,
         @ViewBuilder header: @escaping () -> Header, @ViewBuilder rows: @escaping () -> Rows, @ViewBuilder footer: @escaping () -> Footer) {
        self.selection = selection
        self.maxHeight = maxHeight
        self.pointed = pointed
        self.header = header
        self.rows = rows
        self.footer = footer
    }

    var body: some View {
        ComposerPopupShellLayout(maxHeight: maxHeight) {
            header()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) { rows() }
                        .padding(ComposerPopup.inset)
                }
                .scrollIndicators(.automatic)
                .scrollFade()
                .onAppear { if let selection { proxy.scrollTo(ScrollFadeTarget(selection)) } } // 单子长时,打开就看得到当前那一行
                .onChange(of: selection) { _, id in
                    let byPointer = pointed.id == id
                    pointed.id = nil
                    // 不加锚点:已经看得清就不动,否则挪到最近的一边、让开渐隐
                    if let id, !byPointer { proxy.scrollTo(ScrollFadeTarget(id)) }
                }
            }
            footer()
        }
        // 内容先裁进圆角:滚动时高亮行贴着上下边也不露直角
        .clipShape(RaisedGlassCard.shape)
        .modifier(RaisedGlassCard())
        .contentShape(RaisedGlassCard.shape) // 行与行之间的空也算在弹窗上:点那儿不当成「点别处」
    }
}

extension ComposerPopupShell where Header == EmptyView, Footer == EmptyView {
    /// 没有头尾的:整张都是行
    init(selection: Selection?, maxHeight: CGFloat, pointed: PointedRow<Selection>, @ViewBuilder rows: @escaping () -> Rows) {
        self.init(selection: selection, maxHeight: maxHeight, pointed: pointed, header: { EmptyView() }, rows: rows, footer: { EmptyView() })
    }
}

/// 外壳的排法:头在上、尾在下,都不滚;中间的行放得下就只占行的高,放不下吃满剩下的高、在里面滚。
/// 一遍排完,不靠「量出来再改」(那样头一帧是空的,位置要到下一拍才对);外壳多高就是内容多高,不往可用的高度里撑
struct ComposerPopupShellLayout: Layout {
    /// 外壳最多多高
    let maxHeight: CGFloat

    /// 头、行、尾各自的高;行的高是「内容的理想高」与「扣掉头尾后剩下的」里小的那个。
    /// 头、尾各得是**一个**视图(元组会被拆成好几件):不是三件时就当整张都是行,只按最高封顶
    private func heights(_ subviews: Subviews, width: CGFloat) -> [CGFloat] {
        let wanted = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        guard wanted.count == 3 else { return wanted.map { min($0, maxHeight) } }
        let spare = max(0, maxHeight - wanted[0] - wanted[2])
        return [wanted[0], min(wanted[1], spare), wanted[2]]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return CGSize(width: width, height: heights(subviews, width: width).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (subview, height) in zip(subviews, heights(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
        }
    }
}

/// 指针指着哪一行。放引用类型里:记一笔不该让弹窗重算
@MainActor
final class PointedRow<ID: Hashable> {
    var id: ID?
}

/// 弹窗里一段的小标题
struct ComposerPopupTitle: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(ComposerPopup.detailColor)
            .padding(.horizontal, ComposerPopup.rowSideInset)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}

/// 弹窗里一行的高亮底(悬停与上下键共用同一行)
struct MenuRowHighlight: View {
    let isOn: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: ComposerPopup.rowRadius, style: .continuous)
            .fill(isOn ? SurfaceColors.fillHover : .clear)
    }
}

extension View {
    /// 弹窗里一行的内边距与点击区
    func composerPopupRow() -> some View {
        padding(.vertical, ComposerPopup.rowVerticalInset)
            .padding(.horizontal, ComposerPopup.rowSideInset)
            .contentShape(Rectangle())
    }
}

/// 弹窗摆在哪:盖在对话窗口内容之上,左缘对齐输入卡片,底边浮在卡片顶边上方 `gap`;比卡片宽的收到卡片宽
struct ComposerPopupLayer<Popup: View>: View {
    let card: Anchor<CGRect>
    var maxWidth: CGFloat = .infinity
    /// 点弹窗以外的地方。不给就不接点击:点输入框照常挪光标
    var onTapOutside: (() -> Void)?
    /// 参数是弹窗最多多高
    @ViewBuilder let popup: (CGFloat) -> Popup

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy[card]
            ZStack(alignment: .bottomLeading) {
                if let onTapOutside {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: onTapOutside)
                } else {
                    Color.clear.allowsHitTesting(false)
                }
                popup(ComposerPopup.room(above: frame.minY))
                    .frame(width: min(maxWidth, frame.width))
                    .padding(.leading, frame.minX)
                    .padding(.bottom, proxy.size.height - frame.minY + ComposerPopup.gap)
            }
        }
    }
}

/// 输入卡片在窗口里的位置:两种弹窗都按它定位
struct ComposerCardAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
