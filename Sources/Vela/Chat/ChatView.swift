import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 对话窗口内容(ADR-0021):暖色半透明圆角卡片——顶部身份栏、中间气泡消息、底部圆角输入卡片。
/// 回车发送、⇧回车换行。窗口本身透明无边框外观,卡片的底色与圆角都由这里画。
struct ChatView: View {
    @ObservedObject var feed: ChatFeed
    @ObservedObject var input: ChatInputModel
    /// 置顶开关(ADR-0021 第 7 条):右上角的置顶按钮显示并切换,层级由窗口控制器落
    @ObservedObject var pin: ChatPinModel
    let voice: ChatVoiceInput
    let onSend: (String) -> Void
    let onClose: () -> Void
    /// 任务卡上的放行、停止与读步骤全文(组装根接线;默认不出按钮)
    var taskActions: ChatTaskActions = .inert
    /// 输入框下方的权限档菜单(ADR-0025;组装根接线,不给就不出)
    var permissions: PermissionOptions? = nil

    @State private var inputHeight: CGFloat = 26
    /// 消息列表的哪一侧边缘在渐隐(那一侧还有没露出来的内容)
    @State private var fadedEdges: Edge.Set = []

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
            HStack(spacing: 2) {
                pinButton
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
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }

    /// 置顶开关(ADR-0021 第 7 条):点一下浮到其他窗口前面,再点收回;图标实心 = 置顶中
    private var pinButton: some View {
        Button { pin.toggle() } label: {
            Image(systemName: pin.isPinned ? "pin.fill" : "pin").font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(pin.isPinned ? Color.primary : Color.secondary)
        .help(pin.isPinned ? "取消置顶" : "置顶:浮在其他窗口前面")
        .accessibilityLabel(pin.isPinned ? "取消置顶" : "置顶对话窗口")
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
                .padding(.top, 10)
            }
            .scrollIndicators(.automatic)
            // 边缘渐隐:哪一侧还有没露出来的内容,那一侧的边缘就渐变到透明;内容不满一屏、或已滚到头的那侧不出
            .onScrollGeometryChange(for: Edge.Set.self) { geometry in
                Self.edgesHidingContent(in: geometry)
            } action: { _, edges in
                fadedEdges = edges
            }
            .mask { EdgeFade(edges: fadedEdges) }
            // 列表底下的留白放在滚动区外面:内容的末尾就是最后一条消息的下沿,「下面还有没有内容」才量得准
            .padding(.bottom, 10)
            .onChange(of: feed.messages) { scrollToBottom(proxy) }
            .onChange(of: feed.isRunning) { scrollToBottom(proxy) }
            .onAppear { scrollToBottom(proxy) }
        }
    }

    private static let runningID = -1

    /// 差这么点以内算滚到头:自动滚到底时滚动定位会差半个点到一个点,不算「下面还有内容」
    private static let edgeSlack: CGFloat = 2

    /// 滚动区的上、下哪一侧还有内容没露出来
    private static func edgesHidingContent(in geometry: ScrollGeometry) -> Edge.Set {
        let visible = geometry.visibleRect
        var edges: Edge.Set = []
        if visible.minY > edgeSlack { edges.insert(.top) }
        if geometry.contentSize.height - visible.maxY > edgeSlack { edges.insert(.bottom) }
        return edges
    }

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
    /// 消息气泡的圆角与内边距
    static let bubbleRadius: CGFloat = 16
    static let bubbleInset: CGFloat = 12
    static let bubbleVerticalInset: CGFloat = 8
    /// 气泡对面留的空当:用户的话靠右、助手回复靠左,短消息靠它看得出是哪一边说的
    static let sideGap: CGFloat = 44
    /// 卡片暖棕底色(叠在毛玻璃上);状态浮窗的放行卡用的是同一个颜色
    static let tint = warmCardTint

    /// 分隔线、表格边框:卡片上的半透明白细线
    static let line = Color.white.opacity(0.12)

    /// 助手回复的 markdown 主题:版式沿用 GitHub 主题(标题、列表、代码块、表格),只换掉它写死的配色——
    /// 那套配色是给白底网页设计的:正文带整块底色,代码块、表格行是近黑色,勾选框是浅灰,放到暖色卡片上不是一块黑就是发白。
    /// 正文样式直接长在主题上。别改回 `markdownTextStyle(\.text)` 覆盖:`Markdown` 读的是环境里的 `theme.text`,
    /// 写在 `markdownTheme` 外层的覆盖会被它整份盖掉(2026-12-14 之前就这样静默失效,回复一直是黑底 16pt)。
    /// 每种块样式各写成一个视图(下面的 Reply 开头几个),不在这个初始化表达式里直接调库的辅助修饰符
    /// (`relativePadding`、`markdownMargin` 这些):库是 Swift 5 模式编译的,在这里直接调会报一串 Swift 6
    /// 隔离一致性警告,放进视图的 body 里就没有。
    @MainActor static let replyTheme: Theme = .gitHub
        .text {
            ForegroundColor(.primary)
            FontSize(bodySize)
        }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(.em(0.85))
            BackgroundColor(Color.white.opacity(0.10))
        }
        .heading1 { ReplyHeading(label: $0.label, size: .em(2)) }
        .heading2 { ReplyHeading(label: $0.label, size: .em(1.5)) }
        .heading6 { ReplyHeading(label: $0.label, size: .em(0.85), tint: .secondary, ruled: false) }
        .blockquote { ReplyQuote(label: $0.label) }
        .codeBlock { ReplyCodeBlock(label: $0.label) }
        .table { ReplyTable(label: $0.label) }
        .taskListMarker { ReplyTaskMarker(isCompleted: $0.isCompleted) }
        .thematicBreak { ReplyRule() }
}

/// 回复里的标题:字重半粗;一、二级下面加一道线。行距与上下留白同 GitHub 主题。
private struct ReplyHeading: View {
    let label: BlockConfiguration.Label
    let size: RelativeSize
    /// 字色:六级标题压暗一档(GitHub 主题给它的是一块发灰的写死颜色,卡片上看不清)
    var tint: Color = .primary
    /// 下面加不加线
    var ruled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            label
                .relativePadding(.bottom, length: .em(0.3))
                .relativeLineSpacing(.em(0.125))
                .markdownMargin(top: 24, bottom: 16)
                .markdownTextStyle {
                    FontWeight(.semibold)
                    FontSize(size)
                    ForegroundColor(tint)
                }
            if ruled { Divider().overlay(ChatStyle.line) }
        }
    }
}

/// 回复里任务列表的勾选框:颜色跟着正文走
private struct ReplyTaskMarker: View {
    let isCompleted: Bool

    var body: some View {
        Image(systemName: isCompleted ? "checkmark.square.fill" : "square")
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.secondary)
            .imageScale(.small)
            .relativeFrame(minWidth: .em(1.5), alignment: .trailing)
    }
}

/// 回复里的引用:左侧一道竖条
private struct ReplyQuote: View {
    let label: BlockConfiguration.Label

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.22))
                .relativeFrame(width: .em(0.2))
            label
                .markdownTextStyle { ForegroundColor(.secondary) }
                .relativePadding(.horizontal, length: .em(1))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 回复里的代码块:圆角浅底,长了横向滚动
private struct ReplyCodeBlock: View {
    let label: CodeBlockConfiguration.Label

    var body: some View {
        ScrollView(.horizontal) {
            label
                .fixedSize(horizontal: false, vertical: true)
                .relativeLineSpacing(.em(0.225))
                .markdownTextStyle {
                    FontFamilyVariant(.monospaced)
                    FontSize(.em(0.85))
                }
                .padding(12)
        }
        .background(Color.white.opacity(0.08))  // 比气泡底(0.06)再亮一档,才看得出是独立的一块
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里的表格:细线边框、隔行浅底
private struct ReplyTable: View {
    let label: BlockConfiguration.Label

    var body: some View {
        label
            .fixedSize(horizontal: false, vertical: true)
            .markdownTableBorderStyle(.init(color: ChatStyle.line))
            .markdownTableBackgroundStyle(.alternatingRows(Color.white.opacity(0.07), Color.white.opacity(0.03)))
            .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里的分隔线:一道细线(GitHub 主题这里是一根粗横条,气泡里太重),与标题下的线一致
private struct ReplyRule: View {
    var body: some View {
        Divider()
            .overlay(ChatStyle.line)
            .markdownMargin(top: 24, bottom: 24)
    }
}

/// 消息气泡的底:半透明白圆角块(叠在卡片上)。
private struct ChatBubble: View {
    let fill: Double

    var body: some View {
        RoundedRectangle(cornerRadius: ChatStyle.bubbleRadius, style: .continuous)
            .fill(Color.white.opacity(fill))
    }
}

/// 卡片底:窗口后方毛玻璃 + 暖棕叠色。
/// 卡片底色(对话窗口与任务面板共用)
struct ChatCardBackground: View {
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

/// 进行中:三个跳动的小点,装在助手一侧的小气泡里。
private struct TypingIndicator: View {
    var body: some View {
        HStack(spacing: 0) {
            TimelineView(.animation(minimumInterval: 0.15)) { context in
                let phase = Int(context.date.timeIntervalSinceReferenceDate / 0.3) % 3
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { index in
                        Circle()
                            .fill(Color.white.opacity(index == phase ? 0.75 : 0.30))
                            .frame(width: 6, height: 6)
                    }
                }
                .padding(.horizontal, ChatStyle.bubbleInset)
                .padding(.vertical, 11)
                .background(ChatBubble(fill: 0.06))
            }
            .accessibilityLabel("进行中")
            Spacer(minLength: ChatStyle.sideGap)
        }
    }
}

/// 滚动区的遮罩:渐隐的那侧从透明渐到不透明,其余全不透明。
private struct EdgeFade: View {
    let edges: Edge.Set
    /// 渐隐带的高度
    static let length: CGFloat = 22

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: edges.contains(.top) ? Self.length : 0)
            Rectangle()
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: edges.contains(.bottom) ? Self.length : 0)
        }
        // 渐隐带慢慢长出来、缩回去,不在滚动中突然出现
        .animation(.easeInOut(duration: 0.2), value: edges)
    }
}

/// 一条消息的排版:两边都是气泡——用户的话靠右(气泡里的字逐行靠左),助手回复靠左;工具调用是卡片,提示弱化。
private struct ChatRow: View {
    let kind: ChatFeed.Kind
    /// 插队标记(ADR-0024 4.7 第 2 条):待处理 / 未处理;启动期入口攒着的:待发送
    var mark: ChatFeed.InputMark?
    /// 正在流式写入:先用纯文本(每个增量都重新解析 markdown 太重),完整回复到来再渲染
    var isDraft = false

    var body: some View {
        switch kind {
        case .user(let text, let source):
            HStack(alignment: .top, spacing: 0) {
                Spacer(minLength: ChatStyle.sideGap)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(text)
                        .font(.system(size: ChatStyle.bodySize))
                        .multilineTextAlignment(.leading)  // 气泡靠右,气泡里的字逐行靠左
                        .textSelection(.enabled)
                        .padding(.horizontal, ChatStyle.bubbleInset)
                        .padding(.vertical, ChatStyle.bubbleVerticalInset)
                        .background(ChatBubble(fill: 0.14))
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
            assistantBubble(
                Text(text)
                    .font(.system(size: ChatStyle.bodySize))
                    .foregroundStyle(.secondary))
        case .assistant(let text):
            assistantBubble(
                Markdown(text)
                    .markdownTheme(ChatStyle.replyTheme)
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

    /// 助手一侧的气泡:靠左,内容短就贴着内容,长了最宽到给对侧留出空当为止
    private func assistantBubble(_ content: some View) -> some View {
        HStack(alignment: .top, spacing: 0) {
            content
                .padding(.horizontal, ChatStyle.bubbleInset)
                .padding(.vertical, ChatStyle.bubbleVerticalInset)
                .background(ChatBubble(fill: 0.06))
            Spacer(minLength: ChatStyle.sideGap)
        }
    }
}

/// 工具调用:一张紧凑的调用卡——状态、工具名、参数一句话;失败时附原因。
private struct ToolLine: View {
    let name: String
    let summary: String
    let status: ChatFeed.ToolStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                icon.frame(width: 14)
                Text(name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if case .failed(let detail) = status {
                Text(detail).foregroundStyle(.red.opacity(0.85)).lineLimit(3)
                    .padding(.leading, 20)
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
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
