import AgentCore
import StatusSurface
import SwiftUI

/// 对话窗口输入框下方的权限档菜单(ADR-0025):一粒胶囊显示当前档,点开是自绘的下拉单(PermissionMenuList)。
/// 不用系统菜单:它会把后面卡片的颜色透上来;自绘的底与输入卡片同一张玻璃(RaisedGlassCard),样子照 ZCode 的模式菜单。
/// 下拉单与「点别处收起」画在对话窗口内容那一层、按输入卡片的位置摆(见 ComposerSelectorHookup),这里只管胶囊。
/// 哪种来源起头的任务都按这一档。选了就存下(PermissionModeStore),重启后仍是这一档。
struct PermissionOptionsMenu: View {
    @ObservedObject var options: PermissionOptions
    /// 下拉单开没开(对话窗口内容持有:点别处、切走窗口、按 Esc 都在那边收起)
    @Binding var isOpen: Bool

    var body: some View {
        SelectorButton(symbol: Self.symbol(for: options.mode), tint: Self.tint(for: options.mode), title: options.mode.title, isOpen: $isOpen)
            .help("权限档:\(options.mode.title)——\(options.mode.detail)")
            .accessibilityLabel("权限档")
            .accessibilityValue(options.mode.title)
    }

    /// 图标的颜色:标准档不抢眼(说明文字的灰),放宽与收紧都用颜色提醒现在不是标准档。字三档都是主色:当前是哪一档要一眼看清
    private static func tint(for mode: PermissionMode) -> AnyShapeStyle {
        switch mode {
        case .standard: AnyShapeStyle(SurfaceColors.secondaryTextOnGlass)
        case .autoApprove: AnyShapeStyle(SurfaceColors.orangeOnGlass)
        case .readOnly: AnyShapeStyle(SurfaceColors.blueOnGlass)
        }
    }

    /// 档的图标:胶囊与下拉单里的行用同一个
    static func symbol(for mode: PermissionMode) -> String {
        switch mode {
        case .standard: "shield"
        case .autoApprove: "checkmark.shield"
        case .readOnly: "eye"
        }
    }
}

/// 权限档的下拉单(照 ZCode 的模式菜单):外壳、位置与行的尺寸同命令弹窗(ComposerPopupShell),
/// 每档一行——图标、档名、一句说明,选中的那行右侧打勾。上下键移动的高亮与指针悬停共用同一行
struct PermissionMenuList: View {
    @ObservedObject var options: PermissionOptions
    @Binding var highlighted: Int
    var maxHeight = ComposerPopup.maxHeight
    /// 选中第几档(按 PermissionMode.allCases 的次序)
    let pick: (Int) -> Void
    @State private var pointed = PointedRow<Int>()

    var body: some View {
        ComposerPopupShell(selection: highlighted, maxHeight: maxHeight, pointed: pointed) {
            ForEach(Array(PermissionMode.allCases.enumerated()), id: \.offset) { index, mode in
                SelectorMenuRow(index: index, isCurrent: mode == options.mode, highlighted: $highlighted, pointed: pointed, alignment: .top) {
                    pick(index)
                } label: {
                    Image(systemName: PermissionOptionsMenu.symbol(for: mode))
                        .font(DesignTokens.Typography.iconMd)
                        .frame(width: 18, height: 18)
                        .padding(.top, 1)
                        .foregroundStyle(.primary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode.title).font(DesignTokens.Typography.body).foregroundStyle(.primary).lineLimit(1)
                        Text(mode.detail).font(DesignTokens.Typography.caption).foregroundStyle(ComposerPopup.detailColor).lineLimit(2)
                    }
                }
            }
        }
    }
}
