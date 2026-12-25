import AppKit
import StatusSurface
import SwiftUI

/// 输入框上方的那一排附件:横向排,放不下横向滚。没有附件时整排不出现
struct ComposerAttachmentStrip: View {
    @ObservedObject var input: ChatInputModel

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(input.attachments) { item in
                    AttachmentChip(item: item) { input.removeAttachment(item.id) }
                }
            }
        }
        .scrollIndicators(.automatic)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 一个附件:图片是缩略图,别的是系统图标加文件名;右上角移除
private struct AttachmentChip: View {
    let item: ComposerAttachment
    let remove: () -> Void

    var body: some View {
        content
            .frame(height: Self.side)
            .background(SurfaceColors.fill, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
            .help(item.attachment.path)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.attachment.name)
            .padding(.top, Self.removeOverhang)
            .padding(.trailing, Self.removeOverhang)
            .overlay(alignment: .topTrailing) { removeButton }
    }

    @ViewBuilder
    private var content: some View {
        if let thumbnail = item.thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: Self.side)
        } else {
            FileLabel(path: item.attachment.path, name: item.attachment.name)
                .padding(.horizontal, DesignTokens.Spacing.sm)
        }
    }

    private var removeButton: some View {
        Button(action: remove) {
            Image(systemName: "xmark.circle.fill")
                .font(DesignTokens.Typography.iconSm)
                .symbolRenderingMode(.palette)
                .foregroundStyle(SurfaceColors.text, SurfaceColors.Glass.opaque)
                .frame(width: Self.removeHit, height: Self.removeHit)
                .contentShape(Circle())
        }
        .buttonStyle(CapsuleButtonStyle())
        .help("移除")
        .accessibilityLabel("移除 \(item.attachment.name)")
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
    }

    private static let side: CGFloat = 52
    private static let removeHit: CGFloat = 20
    /// 移除键骑在右上角,露出附件块外面的那一截
    private static let removeOverhang: CGFloat = 6
}

/// 系统的文件图标加文件名(放不下截中间,扩展名看得见)
struct FileLabel: View {
    /// 图标按它取;文件不在了系统给通用图标
    let path: String?
    let name: String

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path ?? ""))
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            Text(name)
                .font(DesignTokens.Typography.label)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 140, alignment: .leading)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 输入卡片底排的附件按钮:与语音按钮同样的圆钮
struct AttachmentButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "paperclip")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                .frame(width: ChatStyle.controlHeight, height: ChatStyle.controlHeight)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fillHover))
        .help("添加附件")
        .accessibilityLabel("添加附件")
    }
}

/// 拖着能收的东西悬在窗口上时的提示。不接鼠标:拖放照旧落在底下的视图上
struct DropHint: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.window, style: .continuous)
        ZStack {
            shape.fill(SurfaceColors.fillEmphasis)
            shape.strokeBorder(SurfaceColors.secondaryText, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
            Label("松开即添加", systemImage: "paperclip")
                .font(DesignTokens.Typography.lead)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .background(SurfaceColors.Glass.opaque, in: Capsule())
        }
        .allowsHitTesting(false)
    }
}
