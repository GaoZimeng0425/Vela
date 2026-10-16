import SwiftUI

/// 浮窗内容模型(单窗多态:M1 = 听写字幕 / 错误文案 两态)。
/// 宽度稳定策略在这层闭环:实测宽度 → WidthStabilizer → stableMinWidth。
@MainActor @Observable
final class CaptionModel {
    enum Form {
        case dictation
        case error
    }

    var form: Form = .dictation
    var text: String = ""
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

    /// 新一轮听写(idle→dictating):清空上一轮残留,宽度重新积累
    func beginDictation(partial: String) {
        form = .dictation
        text = partial
        stabilizer.reset()
        stableMinWidth = 0
    }

    /// 淡出收尾:清场
    func endSession() {
        form = .dictation
        text = ""
        stabilizer.reset()
        stableMinWidth = 0
    }
}

/// 听写形态大号字幕。
///
/// 断行:SwiftUI Text 默认按 UAX #14 断行——CJK 字级可断、
/// 拉丁词级可断,中英混排自然正确(等价 .byCharWrapping 对中文的效果,
/// 且不会把英文单词拦腰斩断);宽度上限由 `maxWidth`(屏宽 60%)约束。
struct CaptionSurfaceView: View {
    let model: CaptionModel

    private var foreground: Color {
        model.form == .error
            ? Color(red: 1, green: 0.27, blue: 0.23)  // error 形态红色文案
            : .white
    }

    var body: some View {
        Text(model.text.isEmpty ? " " : model.text)
            .font(.system(size: 26, weight: .semibold))
            .foregroundStyle(foreground)
            .multilineTextAlignment(.center)
            .lineSpacing(6)
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .frame(maxWidth: model.maxWidth)
            .background(WidthReader(model: model))   // 量换行后的实际宽度
            .frame(minWidth: model.stableMinWidth)   // 历史最大宽:终稿变短也不收缩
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
