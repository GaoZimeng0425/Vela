import AppKit
import StatusSurface
import SwiftUI

/// 输入框上方的那一排附件:横向排,放不下横向滚。没有附件时整排不出现
struct ComposerAttachmentStrip: View {
    @ObservedObject var input: ChatInputModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    // 指向块排在附件块前面,各自内部按加入先后(ADR-0049)
                    ForEach(input.pointed) { item in
                        PointingChip(item: item, order: input.pointed.firstIndex(where: { $0.id == item.id }).map { $0 + 1 } ?? 1) {
                            input.removePointed(item.id)
                        }.id(item.id)
                    }
                    ForEach(Array(input.attachments.enumerated()), id: \.element.id) { order, item in
                        AttachmentChip(item: item, order: order) { input.removeAttachment(item.id) }.id(item.id)
                    }
                    if input.showsReceiving {
                        ReceivingChip(abandon: input.abandonIntakes).id(Self.receivingID)
                    }
                }
            }
            .scrollFade(.horizontal)
            .scrollIndicators(.automatic)
            .fixedSize(horizontal: false, vertical: true)
            // 新加的排在末尾,可能在看得见的范围之外:滚过去
            .onChange(of: input.pointed.last?.id) { reveal(proxy) }
            .onChange(of: input.attachments.last?.id) { reveal(proxy) }
            .onChange(of: input.showsReceiving) { reveal(proxy) }
            .onAppear { reveal(proxy) }
        }
    }

    private static let receivingID = "receiving"

    /// 下一拍再滚:这一拍新的那一块还没排进去
    private func reveal(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            if input.showsReceiving {
                proxy.scrollTo(Self.receivingID, anchor: .trailing)
            } else if let last = input.pointed.last?.id {
                proxy.scrollTo(last, anchor: .trailing)
            } else if let last = input.attachments.last?.id {
                proxy.scrollTo(last, anchor: .trailing)
            }
        }
    }
}

/// 一个附件:图片是缩略图(点一下开大图),别的是系统图标加文件名;右上角移除
private struct AttachmentChip: View {
    let item: ComposerAttachment
    let order: Int
    let remove: () -> Void
    @Environment(\.attachmentGallery) private var gallery
    @State private var canReveal = false

    var body: some View {
        chip
            .help(item.attachment.path)
            // 移除键套在最外面:它骑在缩略图角上,不被点开大图的点击区盖住
            .modifier(ChipRemoveKey(help: "移除", label: "移除 \(item.attachment.name)", action: remove))
    }

    @ViewBuilder
    private var chip: some View {
        if let gallery, let image = viewerImage {
            content
                .modifier(ChipFrame())
                .modifier(OpensImageViewer(gallery: gallery, image: image, order: order,
                                           canReveal: canReveal, label: item.attachment.name))
                .task(id: item.attachment.path) {
                    let path = item.attachment.path
                    canReveal = await Task.detached { MessageAttachmentDisplay.revealableFile(atPath: path) != nil }.value
                }
        } else {
            content
                .modifier(ChipFrame())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.attachment.name)
        }
    }

    private var viewerImage: ViewerImage? {
        guard let thumbnail = item.thumbnail else { return nil }
        let path = item.attachment.path
        return ViewerImage(place: .draft(item.id), source: .draft(URL(fileURLWithPath: path)), name: item.attachment.name,
                           originalPath: path, thumbnail: thumbnail)
    }

    @ViewBuilder
    private var content: some View {
        if let thumbnail = item.thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: ChipFrame.side, height: ChipFrame.side)
                .contentShape(Rectangle()) // 填满裁切只裁画面,不裁点击区:宽图会盖住旁边那块和它的移除键
        } else {
            FileLabel(icon: item.icon, name: item.attachment.name)
                .padding(.horizontal, DesignTokens.Spacing.sm)
        }
    }
}

/// 还有附件没落定时排末尾的占位块;点掉就是不等了
private struct ReceivingChip: View {
    let abandon: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if reduceMotion {
                Image(systemName: "ellipsis").font(DesignTokens.Typography.iconMd)
            } else {
                ProgressView().controlSize(.small)
            }
            Text("正在接收…").font(DesignTokens.Typography.label)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .modifier(ChipFrame())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在接收附件")
        .modifier(ChipRemoveKey(help: "不等了", label: "放弃接收附件", action: abandon))
    }
}

/// 附件块、占位块与指向块共用的底(指向块也用,ADR-0049)
struct ChipFrame: ViewModifier {
    static let side: CGFloat = 52

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        content
            .frame(height: Self.side)
            .background(SurfaceColors.fill, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(SurfaceColors.edge, lineWidth: 1))
    }
}

/// 骑在右上角的移除键(附件块与指向块共用;点击区 20pt)
struct ChipRemoveKey: ViewModifier {
    let help: String
    let label: String
    let action: () -> Void

    private static let hit: CGFloat = 20
    /// 露出块外面的那一截
    private static let overhang: CGFloat = 6

    func body(content: Content) -> some View {
        content
            .padding(.top, Self.overhang)
            .padding(.trailing, Self.overhang)
            .overlay(alignment: .topTrailing) {
                Button(action: action) {
                    Image(systemName: "xmark.circle.fill")
                        .font(DesignTokens.Typography.iconSm)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(SurfaceColors.text, SurfaceColors.Glass.opaque)
                        .frame(width: Self.hit, height: Self.hit)
                        .contentShape(Circle())
                }
                .buttonStyle(CapsuleButtonStyle())
                .help(help)
                .accessibilityLabel(label)
            }
    }
}

/// 系统的文件图标加文件名(放不下截中间,扩展名看得见)
struct FileLabel: View {
    /// 系统的文件图标,调用方事先取好(这里不查磁盘);还没取到时用通用的
    let icon: NSImage?
    let name: String

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            (icon.map { Image(nsImage: $0) } ?? Image(systemName: "doc"))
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

/// 输入卡片底排最左的附件按钮:一粒圆钮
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
