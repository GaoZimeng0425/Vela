import AppKit
import StatusSurface
import SwiftUI

/// 设置「界面预览」页:在用的每种组件各出一份,用真视图加样例数据(PreviewSamples),不是截图,改了样式这里自动跟着变。
/// 样例只有样子:点不到、读屏只念一句是什么,接的也都是空动作——不发请求、不放行、不写设置。
/// 页首选的外观只套在样例上,页面自己照旧跟随系统
struct PreviewSettingsPage: View {
    @State private var appearance = PreviewAppearance.system
    @StateObject private var samples: PreviewSamples
    @Environment(\.colorScheme) private var systemScheme

    /// samples 只有测试才给(好看点过之后有没有动)
    init(samples: @autoclosure @escaping () -> PreviewSamples = PreviewSamples()) {
        _samples = StateObject(wrappedValue: samples())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                header
                PreviewStatusSections(isOnScreen: samples.isOnScreen)
                PreviewChatSections(samples: samples)
                PreviewFloatingSections(samples: samples)
                PreviewMenuBarSection()
            }
            .padding(24)
            .frame(maxWidth: 660, alignment: .leading)
            .environment(\.previewScheme, appearance.scheme ?? systemScheme)
        }
        .background(WindowVisibilityReader { samples.isOnScreen = $0 })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text("现在在用的组件,每种一份。界面和动画都是真的,按钮只有样子,点了不会发生什么。")
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.secondaryText)
            Picker("外观", selection: $appearance) {
                ForEach(PreviewAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
        }
    }
}

/// 样例用哪种外观
enum PreviewAppearance: CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    /// nil = 跟随系统
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension EnvironmentValues {
    /// 预览里的样例此刻用哪种外观(页首的分段控件定)
    @Entry var previewScheme: ColorScheme = .light
}

/// 一组组件的标题
struct PreviewGroupTitle: View {
    private let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(DesignTokens.Typography.title).accessibilityAddTraits(.isHeader)
    }
}

/// 一种组件:名字、一句说明、底板上的样例
struct PreviewSection<Sample: View>: View {
    /// 样例垫在什么上面
    enum Ground {
        /// 直接浮在桌面上(浮窗、小窗、工具栏)
        case desk
        /// 在对话窗口的玻璃卡里
        case window
    }

    let title: String
    let caption: String
    var ground: Ground = .desk
    @ViewBuilder let sample: Sample
    @Environment(\.previewScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(DesignTokens.Typography.bodyStrong)
            Text(caption).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryText)
            DeskBackdrop(scheme: scheme) { grounded }
                // 只有样子:点击、滚轮不进样例(滚的是整页),读屏念一句是什么,不进里面的按钮
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title)的样例")
                .environment(\.colorScheme, scheme)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var grounded: some View {
        switch ground {
        case .desk: sample
        case .window:
            sample
                .padding(18)
                .frame(maxWidth: .infinity)
                .modifier(GlassCard(radius: DesignTokens.Radius.window))
                .padding(.horizontal, 26)
        }
    }
}

/// 报告这一页此刻看不看得见:窗口关掉、收起、被别的窗口完全盖住都算看不见(系统的「遮挡状态」管这三样)。
/// 循环动画据此停下——看不见的窗口里它照样每帧重排
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> WindowVisibilityView { WindowVisibilityView(onChange: onChange) }
    func updateNSView(_ view: WindowVisibilityView, context: Context) {}
}

final class WindowVisibilityView: NSView {
    private let onChange: @MainActor (Bool) -> Void

    init(onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(report), name: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window)
        }
        Task { @MainActor [weak self] in self?.report() } // 不在视图更新中改状态
    }

    @objc private func report() {
        onChange(window?.occlusionState.contains(.visible) == true)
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
