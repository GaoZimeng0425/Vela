import StatusSurface
import SwiftUI

/// 「⋯」(DESIGN.md「Interaction」「更多菜单」):一条、一列的次要操作都收在它里面,点了出系统的菜单。全应用只用这一份。
/// 平时常显,不等悬停;挤在文字行里的用 `inline` 那一档(20×20),别处是图标按钮的 28pt
struct MoreMenu<Items: View>: View {
    /// 悬停提示与读屏念的:「t5 的更多操作」
    var label = "更多操作"
    var inline = false
    @ViewBuilder let items: Items

    private var size: CGFloat { inline ? ActivityMetrics.minHitHeight : 28 }

    var body: some View {
        Menu {
            items
        } label: {
            Image(systemName: "ellipsis")
                .font(inline ? InlineIcon.font : DesignTokens.Typography.iconSm)
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(CapsuleButtonStyle())
        .menuIndicator(.hidden)
        .focusable(false) // 理由同复制按钮(CopyActionButton)
        .help(label)
        .accessibilityLabel(label)
    }
}
