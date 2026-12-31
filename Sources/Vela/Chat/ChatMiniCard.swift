import Session
import StatusSurface
import SwiftUI

/// 对话小卡上写什么:在办的那句话,与现在做到哪儿。从消息列表里取,与对话窗口里看到的是同一份
struct ChatMiniStatus: Equatable {
    enum Doing: Equatable {
        case thinking
        case writing
        /// 问卡挂着,要展开对话窗口才答得了
        case waitingForAnswer
        /// 最近一步工具,在跑的或刚做完的
        case step(ActivityText)
    }

    let ask: String
    let doing: Doing

    init(ask: String, doing: Doing) {
        self.ask = ask
        self.doing = doing
    }

    init(messages: [ChatFeed.Message], draftID: Int?, isAsking: Bool) {
        let opener = ChatTurns.runningTurnID(messages: messages, isRunning: true)
        let turn = messages.lastIndex { $0.id == opener }.map { messages[$0...] } ?? []
        ask = turn.first.map(Self.title) ?? "Vela"
        doing = if isAsking {
            .waitingForAnswer
        } else if let last = turn.last, last.id == draftID, case .assistant(let text) = last.kind, !text.isEmpty {
            .writing
        } else {
            turn.reversed().lazy.compactMap { ActivityText(tool: $0.kind) }.first.map(Doing.step) ?? .thinking
        }
    }

    /// 在办的那句话排成一行;只带附件没打字的写附件名
    private static func title(_ opener: ChatFeed.Message) -> String {
        let text = switch opener.kind {
        case .user(let text, _), .eventLabel(let text, _): text
        default: ""
        }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? opener.attachments.first?.file.name ?? "Vela" : line
    }

    /// 读屏念的那一句
    var spoken: String {
        let now = switch doing {
        case .thinking: "思考中"
        case .writing: "正在写回复"
        case .waitingForAnswer: "等你回答"
        case .step(let text): text.spoken(expanded: nil)
        }
        return "\(ask),\(now)"
    }
}

/// 对话小卡(docs/design/chat-window.md「收起时的小卡」):对话窗口关着、打字的那一轮还在跑时留在桌面上的一张。
/// 工具行、三个点、玻璃都是对话窗口里的那一套;高度固定,换内容时卡不跳
struct ChatMiniCard: View {
    static let width: CGFloat = 320
    /// 浮在桌面上的小卡的左右留白(DESIGN.md「卡的留白」)
    private static let sideInset: CGFloat = 22

    let status: ChatMiniStatus
    var open: () -> Void = {}
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Text(status.ask)
                    .font(DesignTokens.Typography.bodyStrong)
                    .foregroundStyle(SurfaceColors.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // 指着时三个点换成展开的图标:点得开
                TypingIndicator().fixedSize()
                    .opacity(isHovered ? 0 : 1)
                    .overlay(alignment: .trailing) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(DesignTokens.Typography.iconSm)
                            .foregroundStyle(SurfaceColors.text)
                            .opacity(isHovered ? 1 : 0)
                    }
            }
            .frame(height: ActivityMetrics.minHitHeight)
            doing.frame(height: ActivityMetrics.minHitHeight)
        }
        .padding(.horizontal, Self.sideInset)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(width: Self.width)
        .modifier(GlassCard(castsShadow: false)) // 透明窗口,阴影由系统跟着轮廓画
        .microInteractionAnimation(value: isHovered)
        .onHover { isHovered = $0 }
        .help("点一下展开对话窗口;按住能拖走")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.spoken)
        .accessibilityHint("展开对话窗口")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }

    @ViewBuilder private var doing: some View {
        switch status.doing {
        case .thinking: line("思考中…", symbol: "sparkles")
        case .writing: line("正在写回复…", symbol: "text.bubble")
        case .waitingForAnswer:
            ActivityRow(symbol: "questionmark.bubble") { Text("等你回答").fontWeight(.medium) }
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.text)
        case .step(let text): ActivityLine(text: text, isActive: true)
        }
    }

    private func line(_ text: String, symbol: String) -> some View {
        ActivityRow(symbol: symbol) { SweepingText(text: text, isOn: true).fontWeight(.medium) }
            .font(DesignTokens.Typography.body)
            .foregroundStyle(SurfaceColors.secondaryText)
    }
}

/// 接着消息列表与问人中心的小卡
struct ChatMiniLiveCard: View {
    @ObservedObject var feed: ChatFeed
    @ObservedObject var questions: QuestionCenter
    let open: () -> Void

    var body: some View {
        ChatMiniCard(status: ChatMiniStatus(messages: feed.messages, draftID: feed.draftID, isAsking: questions.pending != nil), open: open)
    }
}
