import SwiftUI

// MARK: - 界面预览(设置「界面预览」页的内容)

/// 状态浮窗活体画廊:样例数据驱动真视图渲染,按会话状态逐个展示。
/// 不是静态截图——浮窗样式一改这里自动同步,图标动画(声纹跳动/星芒呼吸)也是真在动。
/// 每个状态上下两份,浅色、深色各一:真的浮窗跟着系统走,平时只看得到其中一种。
@MainActor
public struct CaptionStateGallery: View {
    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                Text("每个会话状态的浮窗样子,上面是浅色外观、下面是深色外观。真实渲染、实时动画,与日常弹出的是同一套视图。")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(SurfaceColors.secondaryText)

                section("听写中", "按住说话:琥珀声纹逐条跳动,流式字幕实时回显", minHeight: 104) {
                    model(.dictation, text: "帮我把这段话改写得更正式一点")
                }

                section("思考中", "转写结束、大脑决策中:星芒呼吸闪烁,流式思考尾部回显", minHeight: 104) {
                    model(.thinking, text: "…需要先定位搜索框,再输入关键词")
                }

                section("执行中", "工具调用滚动:最近 3 条,最新一条最显眼", minHeight: 132) {
                    let m = model(.executing, text: "")
                    m.pushToolLine("[1/3] look 搜索框在屏幕什么位置")
                    m.pushToolLine("[2/3] click [e12] 「前往」按钮")
                    m.pushToolLine("[3/3] type_text 深度学习入门指南")
                    return m
                }

                section("待放行", "有风险的命令先问你:琥珀徽标 + 等宽完整命令,放行才执行", minHeight: 190) {
                    let m = model(.executing, text: "执行命令?\nfind ~/Downloads -maxdepth 1 -type f -mtime -7 -size +1M")
                    m.showGateButtons = true
                    return m
                }

                section("播报中", "结果文字伴随 TTS 朗读,5 秒后整体淡出", minHeight: 104) {
                    model(.speaking, text: "下载目录里有 3 个超过 1GB 的文件,最大的是 Xcode-beta.dmg,占 4.2 GB。")
                }

                section("出错", "红色警告图标,10 秒自动收起", minHeight: 104) {
                    model(.error, text: "听写启动失败:麦克风未授权,去 系统设置 → 隐私与安全性 → 麦克风 开启。")
                }

                menuBarSection
            }
            .padding(24)
            .frame(maxWidth: 660, alignment: .leading)
        }
    }

    // MARK: - 状态卡

    /// 一张预览卡:标题 + 说明 + 桌面质感底板上活体渲染浮窗,浅色、深色各一份
    private func section(
        _ title: String,
        _ caption: String,
        minHeight: CGFloat,
        makeModel: () -> CaptionModel
    ) -> some View {
        let m = makeModel()
        return VStack(alignment: .leading, spacing: 10) {
            Text(title).font(DesignTokens.Typography.bodyStrong)
            Text(caption).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText)
            ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                DeskBackdrop(scheme: scheme) { CaptionSurfaceView(model: m) }
                    .environment(\.colorScheme, scheme)
                    .frame(minHeight: minHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @MainActor
    private func model(_ form: CaptionModel.Form, text: String) -> CaptionModel {
        let m = CaptionModel()
        m.form = form
        m.text = text
        m.maxWidth = 460
        return m
    }

    // MARK: - 菜单栏图标

    /// 菜单栏常驻帆形 logo,不随会话状态变;随状态切换的图标在点开菜单后的第一行(同一张映射表,TransitionPlanner.menuUpdate)
    private var menuBarSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("菜单栏图标").font(DesignTokens.Typography.bodyStrong)
            Text("第一格是常驻菜单栏的帆形 logo,不随状态变;后面几格是点开菜单后第一行的状态图标,与菜单里同步。")
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.secondaryText)

            let samples: [(phase: SessionPhase, label: String)] = [
                (.idle, "空闲"),
                (.dictating(partial: ""), "听写中"),
                (.thinking(detail: ""), "思考中"),
                (.executing(label: "", awaitingApproval: false), "执行中"),
                (.executing(label: "", awaitingApproval: true), "待放行"),
                (.speaking(text: ""), "播报中"),
                (.error(""), "出错"),
            ]
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 14) {
                iconTile("常驻") {
                    Image(nsImage: MenuBarSail.image)
                }
                ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                    iconTile(sample.label) {
                        Image(systemName: sample.phase.menuUpdate.icon)
                            .font(DesignTokens.Typography.iconMd)
                    }
                }
            }
        }
    }

    /// 一格:图标 + 小字标签
    private func iconTile<Icon: View>(_ label: String, @ViewBuilder icon: () -> Icon) -> some View {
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

/// 预览底板:桌面壁纸质感的渐变 + 两团柔光,让玻璃的「透」看得出来。浅色、深色外观各配一张桌面。
struct DeskBackdrop<Content: View>: View {
    let scheme: ColorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            Circle()
                .fill(SurfaceColors.amberTint)
                .frame(width: 170, height: 170)
                .blur(radius: 44)
                .offset(x: -100, y: -28)
            Circle()
                .fill(Color(red: 0.16, green: 0.55, blue: 0.62).opacity(0.18))
                .frame(width: 190, height: 190)
                .blur(radius: 50)
                .offset(x: 104, y: 34)
            content()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .background(LinearGradient(
            colors: scheme == .dark
                ? [Color(red: 0.08, green: 0.12, blue: 0.17), Color(red: 0.09, green: 0.16, blue: 0.18)]
                : [Color(red: 0.80, green: 0.87, blue: 0.93), Color(red: 0.84, green: 0.92, blue: 0.93)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        ))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 1)
        )
    }
}
