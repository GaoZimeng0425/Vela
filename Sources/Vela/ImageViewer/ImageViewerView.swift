import AppKit
import StatusSurface
import SwiftUI

/// 看大图的界面:黑底、图、页码、图注、关闭
struct ImageViewerView: View {
    let model: ImageViewerModel
    /// 透明的图垫一层窗口底色:黑线条图直接放在黑底上就看不见了
    let paper: Color

    var body: some View {
        ZStack {
            SurfaceColors.Viewer.backdrop
                .opacity(model.isOpen ? 1 : 0)
            ForEach(model.pages, id: \.self) { page in
                ImageViewerPage(model: model, page: page, paper: paper)
                    .transition(.identity)
            }
            ImageViewerEventSurface(model: model)
            ImageViewerChrome(model: model)
                .opacity(model.isOpen ? 1 : 0)
        }
        // 对话窗口是透明的,圆角卡片自己画:这一层裁成同样的圆角,四角不露黑色方角
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.window, style: .continuous))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.resize(to: $0) }
        .onAppear { model.arrive() }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel("看大图")
        .accessibilityIdentifier("image-viewer")
    }
}

// MARK: - 一张图

private struct ImageViewerPage: View {
    let model: ImageViewerModel
    let page: Int
    let paper: Color

    var body: some View {
        let frame = model.frame(ofPage: page)
        let drawn = model.drawnSize(ofPage: page)
        PlayableImage(thumbnail: model.images[page].thumbnail, picture: model.picture(page),
                      plays: page == model.index && !model.reducesMotion)
            .frame(width: drawn.width, height: drawn.height)
            .background(paper)
            .frame(width: frame.width, height: frame.height)
            .clipShape(RoundedRectangle(cornerRadius: model.cornerRadius, style: .continuous))
            .position(x: frame.midX, y: frame.midY)
            .opacity(model.imageOpacity)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(model.images[page].name)
            .accessibilityHidden(page != model.index)
            .accessibilityIdentifier("image-viewer-image")
    }
}

/// 静态图直接画;动图逐帧换。窗口看不见时停(DESIGN.md「循环的只在屏上走」),离场也停
private struct PlayableImage: View {
    let thumbnail: NSImage
    let picture: ViewerPicture?
    let plays: Bool
    @State private var frame: CGImage?
    @State private var isOnScreen = false

    private struct Run: Equatable {
        let animation: ObjectIdentifier?
        let runs: Bool
    }

    var body: some View {
        image
            .resizable()
            .interpolation(.high)
            .background(WindowVisibilityReader { isOnScreen = $0 }.accessibilityHidden(true))
            .task(id: Run(animation: picture?.animation.map(ObjectIdentifier.init), runs: plays && isOnScreen)) { await play() }
    }

    private var image: Image {
        if let shown = frame ?? picture?.image { return Image(decorative: shown, scale: 1) }
        return Image(nsImage: thumbnail)
    }

    /// 由谁停:任务随视图离场、换图、窗口看不见而取消
    private func play() async {
        guard plays, isOnScreen, let animation = picture?.animation else { return }
        var number = 0
        while !Task.isCancelled {
            guard let next = await animation.frame(at: number) else { return }
            frame = next.image
            do { try await Task.sleep(for: .seconds(next.seconds)) } catch { return }
            number = (number + 1) % animation.count
        }
    }
}

// MARK: - 压在图上的控件

private struct ImageViewerChrome: View {
    let model: ImageViewerModel

    var body: some View {
        ZStack {
            loadStatus
            VStack {
                topRow
                Spacer()
                // 放大后让出图的下缘
                if !model.zoom.isZoomed { bottomRow }
            }
            .padding(DesignTokens.Spacing.lg)
        }
    }

    private var topRow: some View {
        ZStack {
            if let counter = model.counter {
                Text(counter)
                    .font(DesignTokens.Typography.caption.monospacedDigit())
                    .modifier(ScrimLabel())
                    .accessibilityLabel("第 \(model.index + 1) 张,共 \(model.images.count) 张")
                    .accessibilityIdentifier("image-viewer-counter")
            }
            HStack {
                Button { model.close() } label: {
                    Image(systemName: "xmark")
                        .font(DesignTokens.Typography.iconSm)
                        .foregroundStyle(SurfaceColors.text)
                        .frame(width: ImageViewerStyle.buttonHit, height: ImageViewerStyle.buttonHit)
                        .contentShape(Circle())
                }
                .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.Viewer.scrim))
                .help("关闭(Esc)")
                .accessibilityLabel("关闭大图")
                .accessibilityIdentifier("image-viewer-close")
                Spacer()
            }
        }
    }

    private var bottomRow: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Text(model.current.name)
                .font(DesignTokens.Typography.body)
                .lineLimit(ImageViewerStyle.captionLineLimit)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .modifier(ScrimLabel())
                .accessibilityIdentifier("image-viewer-caption")
            if model.revealable != nil {
                TextButton(title: "在访达中显示") { model.reveal() }
                    .accessibilityIdentifier("image-viewer-reveal")
            }
        }
        .frame(maxWidth: ImageViewerStyle.captionMaxWidth)
    }

    @ViewBuilder
    private var loadStatus: some View {
        switch model.loads[model.index] {
        case .failed:
            TextButton(title: "图没加载出来,点一下重试") { model.retry() }
                .accessibilityIdentifier("image-viewer-retry")
        case .loading:
            ProgressView()
                .controlSize(.small)
                .padding(DesignTokens.Spacing.sm)
                .background(SurfaceColors.Viewer.scrim, in: Circle())
                .allowsHitTesting(false)
                .accessibilityLabel("正在取原图")
        case .loaded, nil:
            EmptyView()
        }
    }
}

/// 图上的文字按钮:底下垫一层黑,压在浅色图上字也看得清
private struct TextButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(DesignTokens.Typography.bodyStrong)
                .foregroundStyle(SurfaceColors.text)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(height: ImageViewerStyle.buttonHit)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.Viewer.scrim))
        .fixedSize()
    }
}

/// 图上的字:压一层黑底,不挡鼠标
private struct ScrimLabel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(SurfaceColors.text)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background(SurfaceColors.Viewer.scrim,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
            .allowsHitTesting(false)
    }
}
