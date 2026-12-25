import AppKit
import StatusSurface
import SwiftUI

/// 消息气泡里展示的一个附件
struct MessageAttachmentDisplay: Identifiable, Equatable, Sendable {
    var id: String { originalPath ?? thumbnail?.path ?? name }
    let name: String
    let isImage: Bool
    /// 缩略图从哪个文件解;没有就只出图标加名字
    let thumbnail: URL?
    /// 点一下在访达里显示它
    let originalPath: String?
}

/// 一条消息带的附件,靠右排(用户的话靠右)
struct MessageAttachments: View {
    let attachments: [MessageAttachmentDisplay]

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, attachment in
                MessageAttachmentItem(attachment: attachment)
            }
        }
    }
}

private struct MessageAttachmentItem: View {
    let attachment: MessageAttachmentDisplay
    @State private var picture: NSImage?

    var body: some View {
        Button(action: reveal) { content }
            .buttonStyle(.plain)
            .help(attachment.originalPath ?? attachment.name)
            .accessibilityLabel("附件 \(attachment.name)")
            .accessibilityHint("在访达中显示")
            .task(id: attachment.thumbnail) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        if let picture {
            Image(nsImage: picture)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: min(Self.maxSize.width, picture.size.width), maxHeight: min(Self.maxSize.height, picture.size.height))
                .clipShape(shape)
                .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        } else {
            FileLabel(path: attachment.originalPath, name: attachment.name)
                .padding(DesignTokens.Spacing.sm)
                .background(SurfaceColors.fill, in: shape)
                .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        }
    }

    private func load() async {
        guard attachment.isImage, let url = attachment.thumbnail else { return picture = nil }
        let pixels = Int(Self.maxSize.width * 2)
        let image = await Task.detached { AttachmentIntake.thumbnail(of: url, maxPixel: pixels) }.value
        picture = image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2)) }
    }

    /// 文件已经不在就不响应
    private func reveal() {
        guard let path = attachment.originalPath, FileManager.default.fileExists(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private static let maxSize = CGSize(width: 180, height: 140)
}
