import StatusSurface
import SwiftUI

/// 从输入卡片弹出的下拉单(命令弹窗含旧对话列表、权限档下拉单)共用的尺寸:外壳、位置、行都从这里取,两种弹窗只差内容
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
    /// 行里说明小字的颜色:与名称同为一级色,主次靠字号分(10 对 13)。二级色在 Liquid Glass 上读不清,白底、黑底都是
    static let detailColor = DesignTokens.Colors.primary
    /// 弹窗最高多高(约 7 行),再多就滚动;DESIGN.md 没给这处的数,按 ZCode 面板的高度定
    static let maxHeight: CGFloat = 280

    /// 输入卡片的顶边在 `cardTop` 时弹窗最多多高:窗口矮、草稿长时跟着收,离窗口顶边留的空与卡片离窗口边的一样
    static func room(above cardTop: CGFloat) -> CGFloat {
        min(maxHeight, max(0, cardTop - gap - ChatStyle.composerMargin))
    }
}

/// 弹窗的外壳:与输入卡片同一张玻璃、同一个圆角;内容高过 `maxHeight` 就在里面滚,`selection` 移到的那行自己滚进可见区
struct ComposerPopupShell<Selection: Hashable, Rows: View>: View {
    let selection: Selection?
    let maxHeight: CGFloat
    @ViewBuilder let rows: Rows

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) { rows }
                    .padding(ComposerPopup.inset)
            }
            .scrollIndicators(.automatic)
            .onChange(of: selection) { _, id in
                if let id { proxy.scrollTo(id) } // 不加锚点:已经看得见就不动,看不见才挪到最近的一边
            }
        }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        // 内容先裁进圆角:滚动时高亮行贴着上下边也不露直角
        .clipShape(RaisedGlassCard.shape)
        .modifier(RaisedGlassCard())
        .contentShape(RaisedGlassCard.shape) // 行与行之间的空也算在弹窗上:点那儿不当成「点别处」
    }
}

/// 弹窗里一行的高亮底(悬停与上下键共用同一行)
struct MenuRowHighlight: View {
    let isOn: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: ComposerPopup.rowRadius, style: .continuous)
            .fill(isOn ? DesignTokens.Colors.fillHover : .clear)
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
