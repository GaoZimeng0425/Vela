import StatusSurface
import SwiftUI

/// 指示条那一层:贴着对话左边缘,在可视的对话区里竖向居中。盖在消息列表上、不占它的宽;审批卡、弹窗、拖放提示盖在它上面
struct MessageRailLayer: View {
    let model: MessageRailModel
    let marks: MessageRail.Marks
    /// 输入卡片在窗口里的位置
    let card: Anchor<CGRect>?
    /// 审批卡比输入卡片高出多少(没有审批是 0)
    let coverOverhang: CGFloat
    /// 列表可视范围的高
    let listHeight: CGFloat
    let jump: (Int) -> Void
    /// 竖带上的滚轮转给它的消息列表
    let glide: ScrollGlide

    var body: some View {
        GeometryReader { proxy in
            if let card {
                let visible = max(0, listHeight - coverOverhang)
                MessageRailColumn(model: model, marks: marks.items, maxHeight: visible * MessageRail.heightShare, jump: jump,
                                  glide: glide)
                    .frame(width: MessageRail.width, height: visible)
                    .offset(y: proxy[card].minY - listHeight)
            }
        }
        .onChange(of: marks, initial: true) { _, new in model.setMarks(new) }
    }
}

private struct MessageRailColumn: View {
    let model: MessageRailModel
    let marks: [MessageRail.Mark]
    let maxHeight: CGFloat
    let jump: (Int) -> Void
    let glide: ScrollGlide
    /// 键盘挪到了第几条
    @FocusState private var focused: Int?

    var body: some View {
        let current = marks.firstIndex { $0.id == model.currentID } ?? max(0, marks.count - 1)
        let layout = MessageRail.Layout(count: marks.count, current: current, maxHeight: maxHeight)
        let shown = (model.hovered ?? focused).flatMap { layout.range.contains($0) ? $0 : nil }
        VStack(spacing: 0) {
            ForEach(Array(layout.range), id: \.self) { index in
                tick(index, isCurrent: index == current, isPointed: index == shown)
                    .opacity(layout.opacity(at: index))
                    .frame(width: MessageRail.width, height: layout.pitch)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            // 整列一起认:在格与格之间移动不闪
            case .active(let point): model.hovered = layout.range.lowerBound + Int(point.y / layout.pitch)
            case .ended: model.hovered = nil
            }
        }
        .overlay(RailWheel(glide: glide))
        .overlay(alignment: .topLeading) {
            if let shown {
                // 高算 0:浮层自己的竖向中线落在这一条上。不用 alignmentGuide:在这儿不生效,浮层会贴在整列的左上角、盖住横线
                preview(marks[shown].summary)
                    .frame(height: 0)
                    .offset(x: MessageRail.width + DesignTokens.Spacing.xs,
                            y: layout.pitch * (CGFloat(shown - layout.range.lowerBound) + 0.5))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("你说过的话")
        .frame(maxHeight: .infinity) // 在可视范围里竖向居中
    }

    private func tick(_ index: Int, isCurrent: Bool, isPointed: Bool) -> some View {
        let length = isPointed ? DesignTokens.Spacing.lg : isCurrent ? DesignTokens.Spacing.md : DesignTokens.Spacing.sm
        return Button { jump(marks[index].id) } label: {
            Capsule()
                .fill(isCurrent || isPointed ? SurfaceColors.text : SurfaceColors.disabledText)
                .frame(width: length, height: MessageRail.thickness)
                .padding(.leading, DesignTokens.Spacing.xs)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .microInteractionAnimation(value: length)
        }
        .buttonStyle(.plain)
        .focused($focused, equals: index)
        .accessibilityLabel("跳到:\(marks[index].summary)")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    /// 那句话的开头:浮在这一条右边,不接鼠标
    private func preview(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.Typography.body)
            .foregroundStyle(SurfaceColors.text)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .frame(width: Self.previewWidth, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .modifier(RaisedGlassCard())
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// 浮层里那句话的宽:最窄的窗口(360)里也放得下
    private static let previewWidth: CGFloat = 240
}
