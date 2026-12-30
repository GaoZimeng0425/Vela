import StatusSurface
import SwiftUI

/// 输入卡片底排能点开下拉单的选择器;同一时刻只开一个
enum ComposerSelector {
    case permission, model
}

extension Binding where Value == ComposerSelector? {
    /// 开着的是不是这一张
    func isOpen(_ selector: ComposerSelector) -> Binding<Bool> {
        Binding<Bool> { wrappedValue == selector } set: { wrappedValue = $0 ? selector : nil }
    }
}

/// 底排的一粒选择按钮(DESIGN.md「选择按钮」),权限档与模型都用它。放得下就写全;放不下先省次要的一截,
/// 再放不下只剩图标,收起来的由悬停提示与读屏写全。
/// 换档的只有里面的字,按钮一直是同一粒:整粒换掉的话,键盘焦点会丢
struct SelectorButton: View {
    let symbol: String
    var tint = AnyShapeStyle(SurfaceColors.secondaryTextOnGlass)
    let title: String
    /// 跟在后面的次要一截
    var detail: String?
    /// 有字时还画不画图标
    var keepsSymbol = true
    @Binding var isOpen: Bool

    var body: some View {
        Button { isOpen.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                if let detail { SelectorLabel(symbol: keepsSymbol ? symbol : nil, tint: tint, title: title, detail: detail) }
                SelectorLabel(symbol: keepsSymbol ? symbol : nil, tint: tint, title: title)
                SelectorLabel(symbol: symbol, tint: tint)
            }
            // 点击区就是这 30pt 高的整条,不收成胶囊:选择器点四个角也该开
        }
        // 下拉单开着时胶囊保持悬停的样子(isOn)
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover, isOn: isOpen))
    }
}

/// 选择按钮里的一档:图标、当前选的、次要的一截(说明文字的灰)、箭头,缺哪样就不画哪样
struct SelectorLabel: View {
    let symbol: String?
    var tint = AnyShapeStyle(SurfaceColors.secondaryTextOnGlass)
    var title: String?
    var detail: String?

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if let symbol { Image(systemName: symbol).foregroundStyle(tint) }
            if let title { Text(title) }
            if let detail { Text(detail).foregroundStyle(SurfaceColors.secondaryTextOnGlass) }
            // 箭头前多让一档,与字分开
            Image(systemName: "chevron.down").font(DesignTokens.Typography.iconXs)
                .padding(.leading, title == nil ? 0 : DesignTokens.Spacing.xs)
        }
        .font(DesignTokens.Typography.label)
        .foregroundStyle(SurfaceColors.text)
        .padding(.horizontal, title == nil ? DesignTokens.Spacing.sm : DesignTokens.Spacing.md)
        .frame(height: ChatStyle.controlHeight)
        .fixedSize()
    }
}

/// 下拉单里的一行:悬停与上下键共用同一行高亮,选中的那行右侧打勾
struct SelectorMenuRow<Label: View>: View {
    let index: Int
    let isCurrent: Bool
    @Binding var highlighted: Int
    let pointed: PointedRow<Int>
    var alignment: VerticalAlignment = .center
    /// 读屏念这一行的一句;不给就用标签里的字
    var accessibilityLabel: String?
    let pick: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: pick) {
            HStack(alignment: alignment, spacing: ComposerPopup.rowSpacing) {
                label
                Spacer(minLength: 0)
                // 对勾的位置给每一行都留着(没选中的那行是透明的),各行的文字起止对齐
                Image(systemName: "checkmark")
                    .font(DesignTokens.Typography.iconSm)
                    .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                    .opacity(isCurrent ? 1 : 0)
            }
            .composerPopupRow()
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .modifier(StatedAccessibilityLabel(text: accessibilityLabel))
        .background(MenuRowHighlight(isOn: highlighted == index))
        .onHover { over in
            guard over else { return }
            pointed.id = index
            highlighted = index
        }
        .id(index)
        .scrollFadeTarget(index)
    }
}

/// 给了句子才改读屏念的;不给,保留 SwiftUI 从标签里拼出来的
private struct StatedAccessibilityLabel: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text { content.accessibilityLabel(text) } else { content }
    }
}
