import AppKit
import ScreenContext
import Session
import StatusSurface
import SwiftUI

/// 草稿里的一处指向(ADR-0049):这一处指点做完的结果,跟着「一条正在组织的输入」走,不跟着一场收音走
struct DraftPointing: Identifiable {
    let id = UUID()
    let input: PointingInput
    /// 屏上记号的序号:块与浮条「已选」行、记号靠它对上,单独取消双向走它(ADR-0049 真机反馈)
    let ordinal: Int
    /// 截图指向的缩略图,后台解好再填上
    var thumbnail: NSImage?
}

/// 随一条输入一起交出的一批指向(ADR-0049):批号 + 全部指向;没有指向就不交
struct DraftPointingBatch: Equatable {
    let owner: UInt64
    let inputs: [PointingInput]
}

extension PointingTool {
    /// 工具栏与对话窗口的下拉单共用,图标不漂移。
    /// 圈选用虚线圆圈,不用 `lasso`:那个符号带个小尾巴,像个聊天气泡(2026-12-20 定)
    var icon: String {
        switch self {
        case .pin: "pin"
        case .lasso: "circle.dashed"
        case .screenshot: "camera.viewfinder"
        }
    }

    /// 装填着的样子:实心的那一款(截图那个符号没有实心款,用一样宽、还认得出相机的圆形实心款)
    var loadedIcon: String {
        switch self {
        case .pin: "pin.fill"
        case .lasso: "circle.dashed.inset.filled"
        case .screenshot: "camera.circle.fill"
        }
    }

    /// 一句说明(对话窗口下拉单里的副文字)
    var entryDetail: String {
        switch self {
        case .pin: "点一下,知道要指的是哪个控件时用"
        case .lasso: "围着它画一圈,说不清是哪个控件时用"
        case .screenshot: "拖个框或点一下窗口,想让 Vela 看这块画面时用"
        }
    }
}

// MARK: - 「指点」按钮

/// 输入卡片底排紧跟附件按钮的「指点」按钮:一粒圆钮,与附件按钮等高(ADR-0049)。
/// 没装填点它开下拉单,装填中点它卸下(动作在外面接);装填中是「正选中着」(悬停常亮、读屏报选中)。
/// 录音中不禁用;审批卡盖住输入卡片时随卡片一起隐去(输入卡片自己的现状)
struct PointingButton: View {
    /// 装填着的工具;nil = 没装填
    let armed: PointingTool?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: armed?.loadedIcon ?? "pin")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(armed == nil ? AnyShapeStyle(SurfaceColors.secondaryTextOnGlass) : AnyShapeStyle(SurfaceColors.text))
                .frame(width: ChatStyle.controlHeight, height: ChatStyle.controlHeight)
                .contentShape(Capsule())
        }
        // 装填态 = 「正选中着」(isOn):悬停高亮常亮,像下拉单开着那样(DESIGN.md「控件的状态」)
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover, isOn: armed != nil))
        .help(armed == nil ? "指点:把指到的界面元素随这条消息发给 Vela" : "指点:再点一下卸下")
        .accessibilityLabel("指点")
        .accessibilityAddTraits(armed == nil ? [] : .isSelected)
    }
}

// MARK: - 指点的下拉单

/// 「指点」的下拉单(照权限档那两张):每行 = 工具图标 + 名称 + 一句说明。
/// 选中的那行不打勾——装填态由底排按钮的正选中态表达,这张单子只管选
struct PointingMenuList: View {
    /// 装填着的工具(nil = 没装填):再选它就是卸下
    let armed: PointingTool?
    @Binding var highlighted: Int
    var maxHeight = ComposerPopup.maxHeight
    /// 选中第几件工具(按 PointingTool.allCases 的次序)
    let pick: (Int) -> Void
    @State private var pointed = PointedRow<Int>()

    var body: some View {
        ComposerPopupShell(selection: highlighted, maxHeight: maxHeight, pointed: pointed) {
            ForEach(Array(PointingTool.allCases.enumerated()), id: \.offset) { index, tool in
                SelectorMenuRow(index: index, isCurrent: tool == armed, highlighted: $highlighted, pointed: pointed,
                                alignment: .top) {
                    pick(index)
                } label: {
                    Image(systemName: tool.icon)
                        .font(DesignTokens.Typography.iconMd)
                        .frame(width: 18, height: 18)
                        .padding(.top, 1)
                        .foregroundStyle(.primary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tool.rawValue).font(DesignTokens.Typography.body).foregroundStyle(.primary).lineLimit(1)
                        Text(tool.entryDetail).font(DesignTokens.Typography.caption).foregroundStyle(ComposerPopup.detailColor).lineLimit(2)
                    }
                }
            }
        }
    }
}

// MARK: - 指向块

/// 输入框上方那一排里的一个指向块:与附件块同一种块,内容 = 序号 + 工具图标 + 角色「标签」
/// (截图指向是缩略图 + 宽×高);右上角移除(ADR-0049)
struct PointingChip: View {
    let item: DraftPointing
    /// 这一块排在第几(显示序号 = 下标 + 1)
    let order: Int
    let remove: () -> Void

    var body: some View {
        content
            .modifier(ChipFrame())
            .help("随这条消息一起发给 Vela")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("第 \(order) 处指向:\(Self.summary(of: item.input))")
            // 块本身的提示是「随这条消息一起发给 Vela」;x 键写它自己的后果
            .modifier(ChipRemoveKey(help: "移除后这一处不随消息发出", label: "移除第 \(order) 处指向", action: remove))
    }

    @ViewBuilder
    private var content: some View {
        if let thumbnail = item.thumbnail {
            HStack(spacing: DesignTokens.Spacing.sm) {
                thumbnailView(thumbnail)
                caption
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
        } else if item.input.imageJPEG != nil {
            // 图还没解出来:先占住那一块,别等缩略图到了整排跳一下
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "camera.viewfinder").font(DesignTokens.Typography.iconMd).foregroundStyle(SurfaceColors.secondaryText)
                caption
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
        } else {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: item.input.tool.icon).font(DesignTokens.Typography.iconMd).foregroundStyle(SurfaceColors.secondaryText)
                caption
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
        }
    }

    /// 截图指向的缩略图:填满裁切,同附件块的图片
    private func thumbnailView(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: ChipFrame.side, height: ChipFrame.side)
            .contentShape(Rectangle()) // 填满裁切只裁画面,不裁点击区
            .accessibilityHidden(true)
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(order)").font(DesignTokens.Typography.lead).foregroundStyle(SurfaceColors.secondaryText)
            Text(Self.summary(of: item.input))
                .font(DesignTokens.Typography.label)
                .lineLimit(2)
                .frame(maxWidth: 120, alignment: .leading)
                .multilineTextAlignment(.leading)
        }
    }

    /// 块上写的那一句:角色「标签」(清洗过的);截图写宽×高(照「用户指了」里的写法)
    static func summary(of input: PointingInput) -> String {
        switch input.tool {
        case .pin, .lasso:
            guard let target = input.target else { return "没认出元素" }
            let role = ScreenSensor.clean(AXSnapshot.Element.shortRole(target.role))
            return "\(role)「\(ScreenSensor.clean(target.label))」"
        case .screenshot:
            guard let region = input.region else { return "截图" }
            return "截图 \(Int(region.width.rounded()))×\(Int(region.height.rounded()))"
        }
    }
}
