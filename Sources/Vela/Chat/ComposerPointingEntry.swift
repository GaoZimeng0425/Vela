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
    /// 截图、圈选指向的缩略图,后台解好再填上
    var thumbnail: NSImage?
    /// 带图的指向存成的附件(ADR-0049 第三轮真机反馈):发送时随这条消息发出;存失败(或还没存好)是 nil
    var attachment: InputAttachment?
}

/// 随一条输入一起交出的一批指向(ADR-0049):批号 + 全部指向;没有指向就不交。
/// `imageNames` 与 `inputs` 对齐:带图的存成了附件的名字(「指点N.jpg」),没有的是空串
struct DraftPointingBatch: Equatable {
    let owner: UInt64
    let inputs: [PointingInput]
    var imageNames: [String] = []
}

extension PointingTool {
    /// 工具栏与对话窗口的下拉单共用,图标不漂移。
    /// 圈选用虚线圆圈,不用 `lasso`:那个符号带个小尾巴,像个聊天气泡(2026-12-20 定)。
    /// 选择器用「点按的光标」——移到哪高亮到哪、点一下选中
    var icon: String {
        switch self {
        case .pin: "pin"
        case .selector: "cursorarrow.click.2"
        case .lasso: "circle.dashed"
        case .screenshot: "camera.viewfinder"
        case .arrow: "arrow.up.right"
        }
    }

    /// 装填着的样子:实心的那一款(截图那个符号没有实心款,用一样宽、还认得出相机的圆形实心款;
    /// 光标符号也没有实心款,装填靠底色 fillActive 区分)
    var loadedIcon: String {
        switch self {
        case .pin: "pin.fill"
        case .selector: "cursorarrow.click.2"
        case .lasso: "circle.dashed.inset.filled"
        case .screenshot: "camera.circle.fill"
        case .arrow: "arrow.up.right" // 没有实心款,装填靠底色区分
        }
    }

    /// 一句说明(对话窗口下拉单里的副文字)
    var entryDetail: String {
        switch self {
        case .pin: "点一下,知道要指的是哪个控件时用"
        case .selector: "移到哪高亮到哪,点一下选中;滚轮换层级,到顶是整个应用"
        case .lasso: "围着它画一圈,说不清是哪个控件时用"
        case .screenshot: "拖个框或点一下窗口,想让 Vela 看这块画面时用"
        case .arrow: "从一处拖到另一处,要说「把这个弄到那里」时用"
        }
    }
}

// MARK: - 「指点」按钮

/// 输入卡片底排紧跟附件按钮的「指点」按钮:一粒圆钮,与附件按钮等高(ADR-0049)。
/// 点一下 = 进入指点:窗口收起、桌面浮出工具胶囊(动作在外面接;ADR-0049 第二轮真机反馈)。
/// 录音中不禁用;审批卡盖住输入卡片时随卡片一起隐去(输入卡片自己的现状)
struct PointingButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "pin")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(AnyShapeStyle(SurfaceColors.secondaryTextOnGlass))
                .frame(width: ChatStyle.controlHeight, height: ChatStyle.controlHeight)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover, isOn: false))
        .help("指点:把指到的界面元素随这条消息发给 Vela")
        .accessibilityLabel("指点")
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

    /// 块上写的那一句:角色「标签」(清洗过的;选择器同图钉,应用级写应用名、窗口级写标题,ADR-0050);
    /// 圈选、截图写宽×高(照「用户指了」里的写法;圈选只取图,ADR-0049 第三轮)
    static func summary(of input: PointingInput) -> String {
        switch input.tool {
        case .pin, .selector:
            guard let target = input.target else { return "没认出元素" }
            if target.role == "AXApplication" { return "应用「\(ScreenSensor.clean(target.appName))」" }
            if target.role == "AXWindow" { return "窗口「\(ScreenSensor.clean(target.label))」" }
            let role = ScreenSensor.clean(AXSnapshot.Element.shortRole(target.role))
            return "\(role)「\(ScreenSensor.clean(target.label))」"
        case .arrow:
            let end = { (target: PointedElement?) in target.map { "「\(ScreenSensor.clean($0.label))」" } ?? "没认出" }
            guard let destination = input.destination else { return end(input.target) }
            return "\(end(input.target)) → \(end(destination.target))"
        case .lasso, .screenshot:
            guard let region = input.region else { return input.tool.rawValue }
            return "\(input.tool.rawValue) \(Int(region.width.rounded()))×\(Int(region.height.rounded()))"
        }
    }
}
