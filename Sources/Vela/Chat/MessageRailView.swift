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

    var body: some View {
        GeometryReader { proxy in
            if let card {
                let visible = max(0, listHeight - coverOverhang)
                MessageRailColumn(model: model, marks: marks.items, maxHeight: visible * MessageRail.heightShare, jump: jump)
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
    /// 键盘挪到了第几条
    @FocusState private var focused: Int?

    var body: some View {
        let current = marks.firstIndex { $0.id == model.currentID } ?? max(0, marks.count - 1)
        let layout = MessageRail.Layout(count: marks.count, current: current, maxHeight: maxHeight)
        let shown = (model.hovered ?? focused).flatMap { layout.range.contains($0) ? $0 : nil }
        VStack(spacing: 0) {
            ForEach(Array(layout.range), id: \.self) { index in
                tick(index, isCurrent: index == current, isPointed: index == shown)
                    .frame(width: MessageRail.width, height: layout.pitch)
            }
        }
        .mask(fade(layout))
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            // 整列一起认:在格与格之间移动不闪
            case .active(let point): model.hovered = layout.range.lowerBound + Int(point.y / layout.pitch)
            case .ended: model.hovered = nil
            }
        }
        .overlay(alignment: .topLeading) {
            if let shown {
                preview(marks[shown].summary)
                    .alignmentGuide(.top) { $0.height / 2 - layout.pitch * (CGFloat(shown - layout.range.lowerBound) + 0.5) }
                    .alignmentGuide(.leading) { _ in -(MessageRail.width + DesignTokens.Spacing.xs) }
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
                .frame(width: length, height: Self.thickness)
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

    /// 只露一段时,没露全的那头渐隐
    private func fade(_ layout: MessageRail.Layout) -> some View {
        let edge = layout.height > 0 ? min(0.5, DesignTokens.Spacing.xxl / layout.height) : 0
        return LinearGradient(stops: [
            .init(color: .black.opacity(layout.fadesTop ? 0 : 1), location: 0),
            .init(color: .black, location: edge),
            .init(color: .black, location: 1 - edge),
            .init(color: .black.opacity(layout.fadesBottom ? 0 : 1), location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }

    /// 线的粗细(没有对应的令牌)
    private static let thickness: CGFloat = 2
    /// 浮层里那句话的宽:最窄的窗口(360)里也放得下
    private static let previewWidth: CGFloat = 240
}
