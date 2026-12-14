import MarkdownUI
import Session
import SwiftUI
import Transcriber

/// 对话窗口内容(ADR-0021):暖色半透明圆角卡片——顶部身份栏、中间气泡消息、底部圆角输入卡片。
/// 回车发送、⇧回车换行。窗口本身透明无边框外观,卡片的底色与圆角都由这里画。
struct ChatView: View {
    @ObservedObject var feed: ChatFeed
    @ObservedObject var input: ChatInputModel
    let voice: ChatVoiceInput
    let onSend: (String) -> Void
    let onClose: () -> Void
    /// 任务卡上的放行、停止与读步骤全文(组装根接线;默认不出按钮)
    var taskActions: ChatTaskActions = .inert
    /// 输入框下方的权限档菜单(ADR-0025;组装根接线,不给就不出)
    var permissions: PermissionOptions? = nil

    @State private var inputHeight: CGFloat = 26

    var body: some View {
        VStack(spacing: 0) {
            header
            messageList
            inputCard
        }
        .background(ChatCardBackground())
        .clipShape(RoundedRectangle(cornerRadius: ChatStyle.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: ChatStyle.cardRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
        .environment(\.colorScheme, .dark)
        .frame(minWidth: 360, minHeight: 360)
        .ignoresSafeArea()  // 内容铺进隐藏的标题栏区域,卡片顶边贴窗口顶边
    }

    // MARK: - 顶部身份栏

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(
                    LinearGradient(
                        colors: [Color(red: 1.0, green: 0.62, blue: 0.45), Color(red: 0.95, green: 0.42, blue: 0.62)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "sparkles").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Vela").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                HStack(spacing: 6) {
                    Circle().fill(feed.isRunning ? Color.orange : Color.green).frame(width: 7, height: 7)
                    Text(feed.isRunning ? "正在处理…" : "在线")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("关闭")
            .accessibilityLabel("关闭对话窗口")
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }

    // MARK: - 消息列表

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if feed.messages.isEmpty {
                        Text("在下面打字,或按住 Agent 热键说话。\n语音和文字在同一条对话里。")
                            .font(.system(size: 13))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    ForEach(feed.messages) { message in
                        // 任务卡只拿自己那张卡的数据:别的卡变了,普通消息行与其他卡不跟着重算
                        if case .task(let taskID) = message.kind {
                            TaskCardRow(taskID: taskID, entry: feed.tasks[taskID], actions: taskActions).id(message.id)
                        } else {
                            ChatRow(kind: message.kind, mark: message.mark, isDraft: message.id == feed.draftID).id(message.id)
                        }
                    }
                    if feed.isRunning {
                        TypingIndicator().id(Self.runningID)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            .scrollIndicators(.automatic)
            .onChange(of: feed.messages) { scrollToBottom(proxy) }
            .onChange(of: feed.isRunning) { scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    private static let runningID = -1

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        let target = feed.isRunning ? Self.runningID : feed.messages.last?.id
        guard let target else { return }
        proxy.scrollTo(target, anchor: .bottom)  // 不加动画:流式每个增量都滚,动画会抖
    }

    // MARK: - 输入卡片

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ChatInputField(
                text: $input.draft, focusToken: input.focusToken, onSubmit: send, height: $inputHeight)
                .frame(height: inputHeight)
                .overlay(alignment: .topLeading) {
                    if input.draft.isEmpty {
                        Text("给 Vela 留言…")
                            .font(.system(size: ChatInputField.font.pointSize))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .padding(.top, 4)
                            .allowsHitTesting(false)
                    }
                }
            HStack(spacing: 14) {
                VoiceInputButton(voice: voice, meter: .microphone)
                Text("⇧↩ 换行").font(.system(size: 11)).foregroundStyle(.tertiary)
                if let permissions { PermissionOptionsMenu(options: permissions) }
                Spacer()
                sendButton
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .background(
            RoundedRectangle(cornerRadius: ChatStyle.inputRadius, style: .continuous)
                .fill(Color.white.opacity(0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: ChatStyle.inputRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        )
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private var sendButton: some View {
        Button(action: send) {
            HStack(spacing: 5) {
                Text("发送").font(.system(size: 13, weight: .medium))
                Image(systemName: "return").font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.white.opacity(canSend ? 0.20 : 0.07)))
            .foregroundStyle(canSend ? Color.primary : Color.secondary.opacity(0.6))
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .help(feed.isRunning ? "发送后插进当前这一轮,下一步就处理" : "发送")
        .accessibilityLabel("发送")
    }

    private var canSend: Bool {
        !input.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        let text = input.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        input.draft = ""
        onSend(text)
    }
}

/// 卡片样式常量。
enum ChatStyle {
    static let cardRadius: CGFloat = 30
    static let inputRadius: CGFloat = 24
    static let bodySize: CGFloat = 13
    /// 卡片暖棕底色(叠在毛玻璃上)
    static let tint = Color(red: 0.30, green: 0.24, blue: 0.24)
}

/// 卡片底:窗口后方毛玻璃 + 暖棕叠色。
private struct ChatCardBackground: View {
    var body: some View {
        ZStack {
            BehindWindowBlur()
            ChatStyle.tint.opacity(0.82)
        }
    }
}

private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = DraggableEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        // 窗口后方模糊由窗口服务器合成,外层 SwiftUI 裁剪管不到:圆角要设在模糊视图自己的层上
        view.wantsLayer = true
        view.layer?.cornerRadius = ChatStyle.cardRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// 卡片空白处按下可拖动窗口(配合窗口的 isMovableByWindowBackground)。
private final class DraggableEffectView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// 进行中:三个跳动的小点,放在助手一侧。
private struct TypingIndicator: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.15)) { context in
            let phase = Int(context.date.timeIntervalSinceReferenceDate / 0.3) % 3
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(Color.white.opacity(index == phase ? 0.75 : 0.30))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.vertical, 4)
        }
        .accessibilityLabel("进行中")
    }
}

/// 一条消息的排版:无底色,用户的话靠右,助手回复靠左铺满,工具与提示弱化。
private struct ChatRow: View {
    let kind: ChatFeed.Kind
    /// 插队标记(ADR-0024 4.7 第 2 条):待处理 / 未处理;启动期入口攒着的:待发送
    var mark: ChatFeed.InputMark?
    /// 正在流式写入:先用纯文本(每个增量都重新解析 markdown 太重),完整回复到来再渲染
    var isDraft = false

    var body: some View {
        switch kind {
        case .user(let text, let source):
            HStack(alignment: .top) {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(text)
                        .font(.system(size: ChatStyle.bodySize))
                        .multilineTextAlignment(.trailing)  // 没有气泡框着,多行也逐行靠右
                        .textSelection(.enabled)
                    if source == .voice {
                        Label("语音", systemImage: "mic.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    if let mark {
                        Label(Self.markText(mark), systemImage: mark == .unprocessed ? "exclamationmark.circle" : "clock")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        case .assistant(let text) where isDraft:
            assistantText(
                Text(text)
                    .font(.system(size: ChatStyle.bodySize))
                    .foregroundStyle(.secondary))
        case .assistant(let text):
            assistantText(
                Markdown(text)
                    .markdownTheme(.gitHub)
                    // 替换主题自带的正文样式(GitHub 主题正文 16pt 且带整块底色)
                    .markdownTextStyle(\.text) {
                        ForegroundColor(.primary)
                        FontSize(ChatStyle.bodySize)
                    }
                    // 不加载任何图片:回复可能被屏幕内容诱导出带外传数据的图片地址,一渲染就会联网
                    .markdownImageProvider(NoImageProvider())
                    .markdownInlineImageProvider(NoInlineImageProvider())
                    .textSelection(.enabled))
        case .tool(_, let name, let summary, let status):
            ToolLine(name: name, summary: summary, status: status)
        case .task:
            EmptyView()  // 任务卡在列表那一层直接画(见 messageList)
        case .eventLabel(let title, let source):
            HStack(spacing: 8) {
                Label("\(source.labelName) · \(title)", systemImage: Self.icon(for: source))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if mark == .unprocessed {
                    Label("未处理", systemImage: "exclamationmark.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        case .notice(let text):
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }

    private static func markText(_ mark: ChatFeed.InputMark) -> String {
        switch mark {
        case .pending: "待处理"
        case .unprocessed: "未处理"
        case .unsent: "待发送"
        }
    }

    private static func icon(for source: ChatFeed.Source) -> String {
        switch source {
        case .voice: "mic.fill"
        case .text: "keyboard"
        case .webhook: "link"
        case .schedule: "clock"
        case .task: "checklist"
        }
    }

    private func assistantText(_ content: some View) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 工具调用:一行紧凑显示,失败时附原因。
private struct ToolLine: View {
    let name: String
    let summary: String
    let status: ChatFeed.ToolStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                icon.frame(width: 14)
                Text(summary.isEmpty ? name : "\(name) \(summary)")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if case .failed(let detail) = status {
                Text(detail).foregroundStyle(.red.opacity(0.85)).lineLimit(3)
                    .padding(.leading, 20)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private var icon: some View {
        switch status {
        case .running: ProgressView().controlSize(.mini)
        case .ok: Image(systemName: "checkmark").foregroundStyle(.green.opacity(0.8))
        case .failed: Image(systemName: "xmark").foregroundStyle(.red)
        }
    }
}

/// 不加载图片(块级):不联网。
private struct NoImageProvider: ImageProvider {
    func makeImage(url: URL?) -> some View { EmptyView() }
}

/// 不加载图片(行内):不联网。
private struct NoInlineImageProvider: InlineImageProvider {
    func image(with url: URL, label: String) async throws -> Image { throw CancellationError() }
}
