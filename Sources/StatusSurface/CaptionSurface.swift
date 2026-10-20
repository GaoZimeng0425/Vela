import SwiftUI

/// 浮窗内容模型(单窗多态,CONTEXT.md「状态浮窗」全集:
/// 听写中 / 思考中 / 执行中(可带放行按钮) / 播报中 / 出错)。
/// 宽度稳定策略在这层闭环:实测宽度 → WidthStabilizer → stableMinWidth。
@MainActor @Observable
final class CaptionModel {
    enum Form {
        case dictation
        case thinking
        case executing
        case speaking
        case error
    }

    var form: Form = .dictation
    var text: String = ""
    /// 门控放行按钮(executing 且 true 时显示;点击经 actionSink 回传)
    var showGateButtons = false
    var approveAction: (@MainActor () -> Void)?
    var denyAction: (@MainActor () -> Void)?
    /// 换行宽度上限(主屏 visibleFrame 宽的 60%,控制器注入)
    var maxWidth: CGFloat = 800
    /// 历史最大文本宽度(防 partial→终稿收缩跳跳闪;会话边界重置)
    private(set) var stableMinWidth: CGFloat = 0

    private var stabilizer = WidthStabilizer()

    /// SwiftUI 侧量到一次实际字幕宽度
    func note(width: CGFloat) {
        stabilizer.note(width)
        stableMinWidth = stabilizer.stableWidth
    }

    /// 新一轮会话(idle→活跃形态):清空上一轮残留(含形态),宽度重新积累
    func beginSession(text: String) {
        form = .dictation
        self.text = text
        showGateButtons = false
        stabilizer.reset()
        stableMinWidth = 0
    }

    /// 淡出收尾:清场
    func endSession() {
        form = .dictation
        text = ""
        showGateButtons = false
        approveAction = nil
        denyAction = nil
        stabilizer.reset()
        stableMinWidth = 0
    }
}

/// 字幕气泡视图:文本 + 状态图标 + 可选放行按钮。
struct CaptionSurfaceView: View {
    let model: CaptionModel

    private var foreground: Color {
        model.form == .error
            ? Color(red: 1, green: 0.27, blue: 0.23)  // error 形态红色文案
            : .white
    }

    private var icon: String {
        switch model.form {
        case .dictation: "🎙"
        case .thinking: "🤔"
        case .executing: "⚙️"
        case .speaking: "💬"
        case .error: "⚠️"
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(icon)
                Text(model.text.isEmpty ? " " : model.text)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(foreground)
                    .multilineTextAlignment(.center)
                    .lineSpacing(6)
            }
            .modifier(WrapWithin(maxWidth: model.maxWidth - 44))  // 44 = 两侧 padding
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .frame(maxWidth: model.maxWidth)
            .background(WidthReader(model: model))   // 量换行后的实际宽度
            .frame(minWidth: model.stableMinWidth)   // 历史最大宽:终稿变短也不收缩

            if model.showGateButtons {
                HStack(spacing: 14) {
                    Button("取消") { model.denyAction?() }
                        .keyboardShortcut(.cancelAction)
                    Button("放行") { model.approveAction?() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.large)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }
}

/// 宿主按理想尺寸布局(sizingOptions = .intrinsicContentSize),理想尺寸提议里没有宽度:
/// 外层 `.frame(maxWidth:)` 只会把单行理想宽裁窄,文字仍按一行算高、尾部省略号
/// (放行面板里整条命令就这样看不到)。这里显式给子视图提议「min(单行宽, 上限)」再算高。
private struct WrapWithin: ViewModifier {
    let maxWidth: CGFloat

    func body(content: Content) -> some View {
        WrapLayout(maxWidth: maxWidth) { content }
    }
}

private struct WrapLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = min(child.sizeThatFits(.unspecified).width, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// 透明背景度量器:上报宿主实际布局宽度(在 minWidth 生效点之内,避免反馈环)。
private struct WidthReader: View {
    let model: CaptionModel

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { model.note(width: geo.size.width) }
                .onChange(of: geo.size.width) { _, new in model.note(width: new) }
        }
    }
}
