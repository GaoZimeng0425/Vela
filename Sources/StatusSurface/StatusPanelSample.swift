import SwiftUI

/// 状态浮窗的样例(设置「界面预览」页用):给一个状态,画出真的浮窗内容,与日常弹出的是同一套视图。
/// 只有样子:没有窗口,按钮不接任何动作,也不挂快捷键(不然回车、Esc 会被样例截走)
@MainActor
public struct StatusPanelSample: View {
    @State private var model: CaptionModel
    private let isOnScreen: Bool

    /// - Parameters:
    ///   - heard: 顶上那行「你说:…」;nil 就不出
    ///   - conversationScope: 「本次一直同意」管多大范围
    ///   - alwaysScope: 「始终允许」管多大范围;nil 就不出这个按钮
    ///   - isOnScreen: 看不看得见;看不见时图标的循环动画停下
    ///   - maxWidth: 连同卡外投影一共最宽多少
    public init(_ phase: SessionPhase, heard: String? = nil, alwaysScope: String? = nil, conversationScope: String = "普通命令",
                isOnScreen: Bool, maxWidth: CGFloat = 460) {
        let model = CaptionModel()
        model.show(phase)
        model.heard = heard
        model.choices = GateChoices(deny: {}, always: alwaysScope.map { GateAlwaysOption(scope: $0) {} },
                                    conversation: GateAlwaysOption(scope: conversationScope) {}, approve: {})
        model.fit(maxWidth: maxWidth)
        _model = State(initialValue: model)
        self.isOnScreen = isOnScreen
    }

    public var body: some View {
        CaptionSurfaceView(model: model, shortcuts: false)
            .onChange(of: isOnScreen, initial: true) { model.isOnScreen = isOnScreen }
    }
}
