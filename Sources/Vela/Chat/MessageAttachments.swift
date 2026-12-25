import AppKit
import Session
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

    /// 点它能在访达里指给用户看的文件;没有原路径或文件已不在就是 nil。
    /// 链接解开:发出前换过干净链接的,定位到的要是原文件
    var revealable: URL? {
        originalPath.flatMap { FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0).resolvingSymlinksInPath() : nil }
    }
}

extension MessageAttachmentDisplay {
    /// 消息列表行上的附件。缩略图只用会话目录里存下的那份 JPEG;没存下的只出图标加名字
    init(_ attachment: ChatAttachment, imageURL: (String) -> URL?) {
        self.init(name: attachment.file.name, isImage: attachment.file.kind == .image,
                  thumbnail: attachment.image.flatMap(imageURL), originalPath: attachment.file.path)
    }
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
    @State private var icon: NSImage?
    @State private var revealable: URL?

    var body: some View {
        item
            .help(revealable?.path ?? attachment.originalPath ?? attachment.name)
            .task(id: attachment) { await load() }
    }

    /// 文件不在就只是一块展示,不当按钮
    @ViewBuilder
    private var item: some View {
        if revealable != nil {
            Button(action: reveal) { content }
                .buttonStyle(.plain)
                .accessibilityLabel("附件 \(attachment.name)")
                .accessibilityHint("在访达中显示")
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("附件 \(attachment.name)")
        }
    }

    @ViewBuilder
    private var content: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        if let picture {
            let size = Self.pictureSize(for: picture.size)
            Image(nsImage: picture)
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .contentShape(shape) // 裁掉的那部分不接点击
                .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        } else {
            FileLabel(icon: icon, name: attachment.name)
                .padding(DesignTokens.Spacing.sm)
                .background(SurfaceColors.fill, in: shape)
                .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        }
    }

    private func load() async {
        let attachment = attachment
        let found = await Task.detached {
            let url = attachment.revealable
            return (url, url.map { NSWorkspace.shared.icon(forFile: $0.path) })
        }.value
        (revealable, icon) = found
        guard attachment.isImage, let url = attachment.thumbnail else { return picture = nil }
        let pixels = Int(Self.maxSize.width * 2)
        let image = await ThumbnailLoader.shared.thumbnail(of: url, maxPixel: pixels)
        picture = image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2)) }
    }

    /// 看见之后文件又没了的,点了不响应
    private func reveal() {
        guard let url = attachment.revealable else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static let maxSize = CGSize(width: 180, height: 140)
    /// 长截图缩进去只剩几个点宽:再窄就看不清、也点不准,多出来的裁掉
    private static let minSide: CGFloat = 44

    /// 图缩进上限之后的大小;不足最小边的补到最小边。框按它给死:给 `maxWidth` 的话框会撑到上限,竖图两边空出一截
    private static func pictureSize(for size: CGSize) -> CGSize {
        let scale = min(1, maxSize.width / max(size.width, 1), maxSize.height / max(size.height, 1))
        return CGSize(width: max(minSide, size.width * scale), height: max(minSide, size.height * scale))
    }
}
