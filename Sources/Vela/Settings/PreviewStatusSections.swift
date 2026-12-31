import StatusSurface
import SwiftUI

/// 界面预览:状态浮窗的每一种样子
struct PreviewStatusSections: View {
    let isOnScreen: Bool

    var body: some View {
        PreviewGroupTitle("状态浮窗")
        PreviewSection(title: "听写中", caption: "按住说话:琥珀声纹逐条跳动,字幕边说边出") {
            StatusPanelSample(.dictating(partial: "帮我把这段话改写得更正式一点"), isOnScreen: isOnScreen)
        }
        PreviewSection(title: "思考中", caption: "主 Agent 在忙:星芒呼吸闪烁,那一行写它在想什么;调工具时写动作名与说明") {
            StatusPanelSample(.thinking(detail: "派活 把上周的会议纪要整理成一页"), heard: "帮我把上周的会议纪要整理一下", isOnScreen: isOnScreen)
        }
        PreviewSection(title: "待放行", caption: "有风险的动作先问你:琥珀徽标、完整的命令,放行才执行;答完直接收起") {
            StatusPanelSample(.awaitingApproval(.one(reason: PreviewSamples.approvalReason)), alwaysScope: PreviewSamples.approvalScope, isOnScreen: isOnScreen)
        }
        PreviewSection(title: "几件一起等放行", caption: "只写件数,到对话窗口里一张张答") {
            StatusPanelSample(.awaitingApproval(.several(count: 3)), isOnScreen: isOnScreen)
        }
        PreviewSection(title: "等你选", caption: "拿不准时问你:点一个就交,也能自己写,能跳过;答完才收起") {
            StatusPanelSample(.awaitingAnswer(PreviewSamples.question), isOnScreen: isOnScreen)
        }
        PreviewSection(title: "播报中", caption: "一边念一边写着结果,念完 5 秒后淡出") {
            StatusPanelSample(.speaking(text: "下载目录里有 3 个超过 1GB 的文件,最大的是 Xcode-beta.dmg,占 4.2 GB。"), isOnScreen: isOnScreen)
        }
        PreviewSection(title: "出错", caption: "红色警告图标,10 秒自动收起") {
            StatusPanelSample(.error("听写启动失败:麦克风未授权,去 系统设置 → 隐私与安全性 → 麦克风 开启。"), isOnScreen: isOnScreen)
        }
    }
}

/// 界面预览:菜单栏常驻的帆形 logo 不随会话状态变;随状态切换的图标在点开菜单后的第一行(同一张映射表,SessionPhase.menuUpdate)
struct PreviewMenuBarSection: View {
    private static let samples: [(phase: SessionPhase, label: String)] = [
        (.idle, "空闲"),
        (.dictating(partial: ""), "听写中"),
        (.thinking(detail: ""), "思考中"),
        (.awaitingApproval(.several(count: 2)), "待放行"),
        (.awaitingAnswer(PreviewSamples.question), "等你答"),
        (.speaking(text: ""), "播报中"),
        (.error(""), "出错"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PreviewGroupTitle("菜单栏图标")
            Text("第一格是常驻菜单栏的帆形 logo,不随状态变;后面几格是点开菜单后第一行的状态图标,与菜单里同步。")
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.secondaryText)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 14) {
                tile("常驻") { Image(nsImage: MenuBarSail.image) }
                ForEach(Self.samples, id: \.label) { sample in
                    tile(sample.label) { Image(systemName: sample.phase.menuUpdate.icon).font(DesignTokens.Typography.iconMd) }
                }
            }
        }
    }

    /// 一格:图标 + 小字标签
    private func tile<Icon: View>(_ label: String, @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: 5) {
            icon().frame(height: 20)
            Text(label)
                .font(DesignTokens.Typography.label)
                .foregroundStyle(SurfaceColors.secondaryText)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(.quaternary.opacity(0.5))
        )
    }
}
