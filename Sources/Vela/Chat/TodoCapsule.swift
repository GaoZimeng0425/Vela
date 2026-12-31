import Observation
import StatusSurface
import SwiftUI

/// 对话窗口那一粒待办胶囊:没做完的待办有几条、点一下打开待办面板、再点一下收起(docs/design/chat-window.md「输入卡片」;
/// 2026-12-31 用户要求「有待办的时候,Composer 上面有个胶囊也能打开」)。
/// 单放一个可观察对象,与 `LatestOffer` 同一个理由:条数变了只有这一粒自己重画,消息列表不跟着重算
@MainActor
@Observable
final class TodoCapsuleOffer {
    /// 没做完的待办有几条;0 = 不出
    private(set) var openCount = 0
    /// 点一下:开关待办面板(组装根接 `TodoPanelSettings.toggleOpen`,与热键同一个)
    let toggle: @MainActor () -> Void

    init(toggle: @escaping @MainActor () -> Void) {
        self.toggle = toggle
    }

    /// 没变就不写
    func update(_ count: Int) {
        if openCount != count { openCount = count }
    }
}

/// 待办胶囊那一层:浮在输入卡片顶边上方、左缘对齐卡片(「回到最新」在正中,两粒不打架)。
/// 审批卡或问卡盖着时不出(那时卡片自己隐去,盖着的卡上不放东西);上面放不下(窗口小、卡长)也不出。
/// 盖在消息列表上,列表末尾替它多留一截(ChatView.listBottomGap);弹窗、拖放提示、看大图这些盖在它上面
struct TodoCapsuleLayer: View {
    let offer: TodoCapsuleOffer
    /// 输入卡片在窗口里的位置
    let card: Anchor<CGRect>?
    /// 审批卡比输入卡片高出多少(没有审批是 0);不为 0 时不出
    let coverOverhang: CGFloat
    /// 列表可视范围的高:放不下这一粒时不出,免得压到顶栏上
    let listHeight: CGFloat

    private var isShown: Bool { offer.openCount > 0 }

    var body: some View {
        if let card, coverOverhang == 0, DesignTokens.Spacing.sm + ChatStyle.controlHeight <= listHeight {
            GeometryReader { proxy in
                let frame = proxy[card]
                HStack {
                    if isShown { TodoCapsuleButton(count: offer.openCount, action: offer.toggle).transition(.opacity) }
                    Spacer(minLength: 0)
                }
                .frame(width: frame.width, height: ChatStyle.controlHeight)
                .microInteractionAnimation(value: isShown)
                .position(x: frame.midX, y: frame.minY - DesignTokens.Spacing.sm - ChatStyle.controlHeight / 2)
            }
        }
    }
}

/// 那一粒:`checklist` 图标加「3 条待办」,与「回到最新」同一种胶囊(第 2 层的玻璃)
private struct TodoCapsuleButton: View {
    let count: Int
    let action: @MainActor () -> Void

    var body: some View {
        Button {
            action()
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "checklist").font(DesignTokens.Typography.iconSm)
                    .accessibilityHidden(true)
                Text("\(count) 条待办").font(DesignTokens.Typography.label)
            }
            .foregroundStyle(SurfaceColors.text)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(height: ChatStyle.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle())
        .modifier(RaisedGlassCapsule())
        .help("打开或收起待办面板")
        .accessibilityLabel("打开或收起待办面板,\(count) 条待办")
    }
}
