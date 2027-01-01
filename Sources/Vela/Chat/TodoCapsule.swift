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
    /// 点一下:开关待办面板的「待办」那一格(组装根接 `TodoPanelController.toggle`)
    let toggle: @MainActor () -> Void

    init(toggle: @escaping @MainActor () -> Void) {
        self.toggle = toggle
    }

    /// 没变就不写
    func update(_ count: Int) {
        if openCount != count { openCount = count }
    }
}

/// 待办、定时、记忆三粒胶囊那一层:浮在输入卡片顶边上方、左缘对齐卡片,依次挨着(「回到最新」在正中,互不压住)。
/// 审批卡或问卡盖着时不出(那时卡片自己隐去,盖着的卡上不放东西);上面放不下(窗口小、卡长)也不出。
/// 盖在消息列表上,列表末尾替它多留一截(ChatView.listBottomGap);弹窗、拖放提示、看大图这些盖在它上面
struct ComposerCapsuleLayer: View {
    let todo: TodoCapsuleOffer?
    let schedule: ScheduleCapsuleOffer?
    /// 记忆那一粒一直在
    let memory: MemoryPanelModel?
    /// 输入卡片在窗口里的位置
    let card: Anchor<CGRect>?
    /// 审批卡比输入卡片高出多少(没有审批是 0);不为 0 时不出
    let coverOverhang: CGFloat
    /// 列表可视范围的高:放不下这一排时不出,免得压到顶栏上
    let listHeight: CGFloat

    /// 正中给「回到最新」留的宽(它实际约 85)
    private static let latestWidth: CGFloat = 96

    private var todoCount: Int { todo?.openCount ?? 0 }
    private var scheduleCount: Int { schedule?.entries.count ?? 0 }

    var body: some View {
        if let card, coverOverhang == 0, DesignTokens.Spacing.sm + ChatStyle.controlHeight <= listHeight {
            GeometryReader { proxy in
                let frame = proxy[card]
                // 几粒同进退:放得下都写全,放不下都只剩图标与数字(记忆没有数字,只剩图标)
                ViewThatFits(in: .horizontal) {
                    capsules(full: true)
                    capsules(full: false)
                }
                .frame(width: max(0, (frame.width - Self.latestWidth) / 2 - DesignTokens.Spacing.sm), alignment: .leading)
                .frame(width: frame.width, height: ChatStyle.controlHeight, alignment: .leading)
                .microInteractionAnimation(value: [todoCount > 0, scheduleCount > 0])
                .position(x: frame.midX, y: frame.minY - DesignTokens.Spacing.sm - ChatStyle.controlHeight / 2)
            }
        }
    }

    private func capsules(full: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if let todo, todoCount > 0 {
                ComposerCapsuleButton(symbol: "checklist", text: full ? "\(todoCount) 条待办" : "\(todoCount)",
                                      hint: "\(todoCount) 条待办,点一下打开或收起", label: "打开或收起待办面板,\(todoCount) 条待办", action: todo.toggle)
                    .transition(.opacity)
            }
            if let schedule, scheduleCount > 0 {
                ComposerCapsuleButton(symbol: "clock", text: full ? "\(scheduleCount) 个定时" : "\(scheduleCount)",
                                      hint: "\(scheduleCount) 个定时,点一下打开或收起", label: "打开或收起定时,\(scheduleCount) 个",
                                      action: { schedule.toggle() })
                    .transition(.opacity)
            }
            if let memory {
                ComposerCapsuleButton(symbol: "brain.head.profile", text: full ? "记忆" : nil,
                                      hint: "记忆,点一下打开或收起", label: "打开或收起记忆", action: { memory.toggle() })
            }
        }
    }
}

/// 那一粒:图标加字,与「回到最新」同一种胶囊(第 2 层的玻璃)
private struct ComposerCapsuleButton: View {
    let symbol: String
    /// nil = 只有图标,收窄成一个圆
    let text: String?
    let hint: String
    /// 读屏念的一句
    let label: String
    let action: @MainActor () -> Void

    var body: some View {
        Button {
            action()
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: symbol).font(DesignTokens.Typography.iconSm)
                    .accessibilityHidden(true)
                if let text { Text(text).font(DesignTokens.Typography.label).lineLimit(1).fixedSize() }
            }
            .foregroundStyle(SurfaceColors.text)
            .padding(.horizontal, text == nil ? 0 : DesignTokens.Spacing.md)
            .frame(width: text == nil ? ChatStyle.controlHeight : nil, height: ChatStyle.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle())
        .modifier(RaisedGlassCapsule())
        .help(hint)
        .accessibilityLabel(label)
    }
}
