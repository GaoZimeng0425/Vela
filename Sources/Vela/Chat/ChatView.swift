import AgentCore
import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 对话窗口内容(ADR-0021):墨玻璃圆角卡片(全应用同一张玻璃方子,见 GlassCard)。消息列表铺满整张卡片,按轮排——
/// 过程收在组头下,只留最终回复(第 8、9 条);顶栏与输入卡片浮在列表上,消息滚过时从两者底下穿过:
/// 顶栏底下是边缘模糊过渡;输入卡片是浮起来的卡片(RaisedGlassCard),消息滚近它时也由底边的过渡糊开。
/// 回车发送、⇧回车换行。窗口本身透明无边框外观,玻璃底与圆角由 GlassCard 画,阴影系统跟着卡片轮廓画。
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
    /// 输入框的「/ 与 $ 命令弹窗」(窗口控制器持有;不给就不出;接线在 ComposerMenuHookup)
    var composerMenu: ComposerMenuModel? = nil

    @State private var inputHeight: CGFloat = 26
    /// 各轮的过程展开还是收起:只记用户点过的;没点过的按默认——跑完的收起,还在跑或没有最终回复的摊开
    @State private var historyOverrides: [Int: Bool] = [:]
    /// 展开着的工具组(按组里第一条消息的号)
    @State private var openGroups: Set<Int> = []
    /// 看着跑完的各轮用了几秒,按轮首条消息的号记(回填的历史没有时刻,量不到)
    @State private var clocks = TurnClocks()
    /// 列表往哪儿滚(发出的话贴顶、该在的位置保持住;逻辑在 ChatScrollFollow)。视图的代码只读得到「贴顶的是哪一句」:
    /// 用户滚动时每一拍都在变的那些(这一回从哪儿开始、谁刚动过列表……)不进视图状态,放 ScrollScratch
    @State private var sentTurnID: Int?
    /// 列表可视范围的高:顶栏下沿到输入卡片上沿。只在窗口大小变了的时候才变——视图状态一变整个列表都要重算
    @State private var listHeight: CGFloat = 0
    @State private var scrollScratch = ScrollScratch()
    /// 权限档的下拉单:开没开、键盘高亮在第几档。下拉单与「点别处收起」画在这一层(见 permissionMenuLayer):
    /// 点窗口里任何别处都要收起;胶囊在输入卡片里,只把自己的位置报上来
    @State private var permissionMenu = PermissionMenuState()
    @State private var permissionMenuKeys = PermissionMenuKeys()

    var body: some View {
        messageList
        .overlayPreferenceValue(PermissionMenuAnchorKey.self) { permissionMenuLayer($0) }
        .modifier(ComposerMenuHookup(model: composerMenu, permissionMenuOpen: permissions.map { _ in $permissionMenu.isOpen }))
        // 窗口级的大卡:第 1 层玻璃面,窗口透明的阴影交给系统(castsShadow: false)
        .modifier(GlassCard(radius: DesignTokens.Radius.window, castsShadow: false))
        // GlassCard 只画底:滚过的消息内容自己裁进圆角
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.window, style: .continuous))
        .environment(\.colorScheme, .dark)
        .frame(minWidth: 360, minHeight: 360)
        .ignoresSafeArea()  // 内容铺进隐藏的标题栏区域,卡片顶边贴窗口顶边
        .onChange(of: feed.isRunning) { _, _ in trackTurnClock(allowStart: true) }
        .onChange(of: feed.messages) { _, _ in trackTurnClock(allowStart: false) }  // 运行中轮到下一句输入时换表
        .onChange(of: permissionMenu.isOpen) { _, open in
            if open {
                permissionMenu.highlighted = PermissionMode.allCases.firstIndex(of: permissions?.mode ?? .standard) ?? 0
                permissionMenuKeys.install { action in
                    if let mode = permissionMenu.apply(action) { permissions?.select(mode) }
                }
            } else {
                permissionMenuKeys.remove()
            }
        }
        .onDisappear { permissionMenuKeys.remove() }
        // 窗口不再是 key(切去了别的应用或别的窗口):下拉单收起
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            permissionMenu.isOpen = false
        }
    }

    // MARK: - 顶部身份栏

    private var header: some View {
        HStack(spacing: 12) {
            // 头像:帆形 logo 染白(应用自己的标记,DESIGN.md「对话窗口顶栏」)
            Image(nsImage: MenuBarSail.image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.white)
                .frame(height: Self.avatarHeight)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Vela").font(DesignTokens.Typography.title).foregroundStyle(.primary)
                HStack(spacing: 6) {
                    Circle().fill(feed.isRunning ? DesignTokens.Colors.orange : DesignTokens.Colors.green)
                        .frame(width: Self.statusDotSize, height: Self.statusDotSize)
                    Text(feed.isRunning ? "正在处理…" : "在线")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            HStack(spacing: 2) {
                pinButton
                Button(action: onClose) {
                    Image(systemName: "xmark").font(DesignTokens.Typography.iconSm)
                        .frame(width: Self.iconButtonHit, height: Self.iconButtonHit)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CapsuleButtonStyle())
                .foregroundStyle(.secondary)
                .help("关闭")
                .accessibilityLabel("关闭对话窗口")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 8)
        // 整条顶栏连空白处一起接住点击与拖动:底下压着可选中文字的气泡,别让点击穿过去;空白处拖动照旧能挪窗口
        .contentShape(Rectangle())
    }

    /// 置顶开关(ADR-0021 第 7 条):点一下浮到其他窗口前面,再点收回;图标实心 = 置顶中
    private var pinButton: some View {
        Button { pin.toggle() } label: {
            Image(systemName: pin.isPinned ? "pin.fill" : "pin").font(DesignTokens.Typography.iconSm)
                .frame(width: Self.iconButtonHit, height: Self.iconButtonHit)
                .contentShape(Rectangle())
        }
        .buttonStyle(CapsuleButtonStyle())
        .foregroundStyle(pin.isPinned ? Color.primary : Color.secondary)
        .help(pin.isPinned ? "取消置顶" : "置顶:浮在其他窗口前面")
        .accessibilityLabel(pin.isPinned ? "取消置顶" : "置顶对话窗口")
    }

    // MARK: - 消息列表

    private var messageList: some View {
        let blocks = ChatTurns.blocks(messages: feed.messages, isRunning: feed.isRunning)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: Self.listSpacing) {
                        if feed.messages.isEmpty {
                            Text("在下面打字,或按住 Agent 热键说话。\n语音和文字在同一条对话里。")
                                .font(DesignTokens.Typography.body)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        }
                        // 按轮排(照 ZCode):一句输入开一轮,过程收在组头下,只留最终回复露在外面
                        ForEach(blocks, id: \.id) { block in
                            switch block {
                            case .loose(let messages):
                                ForEach(messages) { message in row(message) }
                            case .turn(let turn):
                                if let room = room(underSentTurn: turn, in: blocks) {
                                    // 发出的那句话的这一轮:底下留出可视范围剩下的高,它才贴得到顶上。列表始终对齐到最末,
                                    // 所以回复没写满一屏时这一轮的顶正好在顶栏下沿、列表不动;写满了这一轮高出可视范围,就跟着底走。
                                    // 「进行中」那一行也收进来:它和这一轮一起算有没有写满
                                    VStack(alignment: .leading, spacing: 0) {
                                        turnBody(turn)
                                        if feed.isRunning { runningIndicator.padding(.top, Self.listSpacing) }
                                    }
                                    .frame(minHeight: room, alignment: .top)
                                } else {
                                    turnBody(turn)
                                }
                            }
                        }
                        if feed.isRunning, !sentTurnIsLast(in: blocks) { runningIndicator }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, Self.listBottomInset)  // 滚到底时,最后一条消息与输入卡片之间留一道空
                    // 列表的最末:跟底时滚到它,底部那道空才留在可视范围里。它包在按需排版的列表外面、总在,不用等哪个块排出来
                    Color.clear.frame(width: 0, height: 0).id(Self.listEndID)
                }
            }
            .scrollIndicators(.automatic)
            // 顶栏当「条」用:消息滚到它下面时,系统在它底下做背景模糊(输入卡片不是条,底边的过渡在下面单独开)
            .safeAreaBar(edge: .top, spacing: 0) { header }
            .scrollEdgeEffectStyle(.soft, for: .top)  // 柔和过渡;系统默认由它按平台与场景挑,这里定下来
            // 输入卡片浮在列表上:消息照常滚到它下面,滚近时由底边的柔和过渡糊开;卡片自己带底(见 inputCard)
            .safeAreaInset(edge: .bottom, spacing: 0) { inputCard }
            .scrollEdgeEffectStyle(.soft, for: .bottom)  // 与顶栏同一种过渡:消息滚近输入卡片时糊开
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in geometryChanged(from: old, to: new, proxy: proxy) }
            .onChange(of: feed.messages) { old, new in
                if scrollScratch.follow.messagesChanged(from: old, to: new) {
                    historyOverrides = [:]  // 换了一场对话:行号从头排,上一场里点开着的那几轮在这儿是别的轮
                    openGroups = []
                }
                syncSentTurn()
                scrollToTarget(proxy)
            }
            .onChange(of: feed.isRunning) { scrollToTarget(proxy) }
            .onAppear {
                scrollScratch.follow.reappeared()
                scrollToTarget(proxy)
            }
        }
    }

    /// 跑着的时候这一轮末尾的那一行:主 Agent 在等放行就出放行条(与任务卡上同一套零件,ADR-0037 第 5 条),
    /// 不然是「进行中」。放行条自己观察放行中心,挂出来、收回去都跟着变
    private var runningIndicator: some View { MainApprovalIndicator(approvals: taskActions.approvals) }

    /// 消息列表的一行。任务卡只拿自己那张卡的数据:别的卡变了,普通消息行与其他卡不跟着重算
    @ViewBuilder
    private func row(_ message: ChatFeed.Message) -> some View {
        if case .task(let taskID) = message.kind {
            TaskCardRow(taskID: taskID, entry: feed.tasks[taskID], actions: taskActions,
                        onExpansionChange: { open in toggleHistory("task-\(taskID)", open: open) })
                .id(message.id)
        } else {
            ChatRow(kind: message.kind, mark: message.mark, isDraft: message.id == feed.draftID).id(message.id)
        }
    }

    /// 一轮:输入、任务卡、提示行与最终回复露在外面,过程(工具调用、最终回复之前的文字)收在组头下。
    /// 还在这次运行里的轮(正在跑的,和它后面还没轮到的)过程摊开、不出组头;没有最终回复的轮(出错、被打断)也摊开
    @ViewBuilder
    private func turnBody(_ turn: ChatTurns.Turn) -> some View {
        let firstHistory = turn.items.firstIndex { item in if case .history = item { true } else { false } }
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(turn.items.enumerated()), id: \.element.id) { index, item in
                switch item {
                case .history(let messages):
                    // 组头只出一次,放在第一段过程前面
                    if index == firstHistory, !turn.isRunning {
                        HistoryHeader(label: ChatTurns.historyLabel(workedSeconds: clocks.workedSeconds(of: turn.firstID, isLive: turn.isRunning, now: .now)),
                                      open: historyOpen(turn)) {
                            // 点开是用户在看历史,列表停住(见 toggleHistory)
                            if historyOpen(turn) { historyClosed(of: turn) } else { toggleHistory("turn-\(turn.firstID)", open: true) }
                            historyOverrides[turn.firstID] = !historyOpen(turn)
                        }
                    }
                    if historyOpen(turn) { historyChunk(messages, done: !turn.isRunning) }
                case .shown(let message):
                    row(message)
                }
            }
        }
        .stateChangeAnimation(value: historyOpen(turn))
        // 跑完之后过程自动收起,里面点开的工具组跟着看不见了:用户点的那条路自己在点的时候报,这里管自动的这条
        .onChange(of: historyOpen(turn)) { _, open in
            if !open { historyClosed(of: turn) }
        }
    }

    private func historyOpen(_ turn: ChatTurns.Turn) -> Bool {
        historyOverrides[turn.firstID] ?? (turn.isRunning || !turn.hasFinalReply)
    }

    /// 一轮的过程从摊开变成收起(跑完自动收起,或用户点的):里面点开的工具组跟着看不见了,替它们报收起。
    /// 不报的话它们的记号一直在,「全收起来」永远等不到,列表就一直不跟着走(见 ChatScrollFollow.historyClosed)。
    /// 工具组自己的开合记号(openGroups)不动:再点开这一轮时它们照旧是开着的
    private func historyClosed(of turn: ChatTurns.Turn) {
        toggleHistory("turn-\(turn.firstID)", open: false)
        for case .history(let messages) in turn.items {
            for case .group(let group, _) in ChatToolGroups.items(in: messages) where openGroups.contains(group[0].id) {
                toggleHistory("group-\(group[0].id)", open: false)
            }
        }
    }

    /// 一段过程:连着的、认得类别的工具调用合成一组(组头报个数,点开才见每一行),其余各占一行
    @ViewBuilder
    private func historyChunk(_ messages: [ChatFeed.Message], done: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ChatToolGroups.items(in: messages), id: \.id) { item in
                switch item {
                case .row(let message):
                    row(message)
                case .group(let messages, let categories):
                    ToolGroup(messages: messages, categories: categories, done: done,
                              open: openGroups.contains(messages[0].id)) { toggleGroup(messages[0].id) }
                }
            }
        }
    }

    /// 点开一轮的过程、一个工具组、一张任务卡是用户在看历史:列表停住,展开出来的内容才出现在组头的下面;
    /// 全收起来之后接着追(见 ChatScrollFollow.historyOpened)。`key` 是这一处的记号
    private func toggleHistory(_ key: String, open: Bool) {
        if open { scrollScratch.follow.historyOpened(key) } else { scrollScratch.follow.historyClosed(key) }
    }

    private func toggleGroup(_ firstID: Int) {
        toggleHistory("group-\(firstID)", open: !openGroups.contains(firstID))
        if !openGroups.insert(firstID).inserted { openGroups.remove(firstID) }
    }

    /// 计时跟着正在跑的那一轮走(逻辑在 TurnClocks)
    private func trackTurnClock(allowStart: Bool) {
        clocks.track(runningTurnID: ChatTurns.runningTurnID(messages: feed.messages, isRunning: feed.isRunning),
                     now: .now, allowStart: allowStart)
    }

    /// 权限档的下拉单(照 ZCode 的模式菜单):盖在整个窗口内容之上,锚在胶囊上方;底下垫一层透明的,接住「点别处」
    @ViewBuilder
    private func permissionMenuLayer(_ anchor: Anchor<CGRect>?) -> some View {
        if permissionMenu.isOpen, let permissions, let anchor {
            GeometryReader { proxy in
                let frame = proxy[anchor]
                ZStack(alignment: .bottomLeading) {
                    Color.clear.contentShape(Rectangle()).onTapGesture { permissionMenu.isOpen = false }
                    PermissionMenuList(options: permissions, highlighted: $permissionMenu.highlighted) { mode in
                        permissions.select(mode)
                        permissionMenu.isOpen = false
                    }
                    .frame(width: Self.permissionMenuWidth)
                    // 左缘与胶囊对齐:胶囊左右各留 12,下拉单里图标的横位置(外留白 4 加行内留白 8)正好对上胶囊里的图标;贴到卡片边就不让了
                    .padding(.leading, min(max(frame.minX, 8), max(proxy.size.width - Self.permissionMenuWidth - 8, 8)))
                    .padding(.bottom, proxy.size.height - frame.minY + 4)
                }
            }
        }
    }

    /// 下拉单的宽度。ZCode 的是 256,它的说明短;这里的档位说明长一些,加宽到两句说明各占一行
    private static let permissionMenuWidth: CGFloat = 296

    /// 顶栏头像的高度:帆形 logo 实心、显得重,28 与「Vela」标题的视觉重量相配(DESIGN.md 没给数,按视觉重量定)
    private static let avatarHeight: CGFloat = 28
    /// 顶栏状态点的直径(DESIGN.md「状态点」:7pt,没有令牌)
    private static let statusDotSize: CGFloat = 7
    /// 图标按钮(置顶、关闭)的点击区(DESIGN.md「图标按钮」:28pt)
    private static let iconButtonHit: CGFloat = 28

    /// 列表里行与块的间距
    private static let listSpacing: CGFloat = 12
    /// 滚到底时,最后一条消息与输入卡片之间留的空(DESIGN.md「卡的留白」:窗口级大卡的列表底 10–12)
    private static let listBottomInset: CGFloat = 10
    /// 列表最末那个看不见的记号的标识;与块的标识(「turn-」「loose-」开头)不会撞
    static let listEndID = "list-end"

    /// 发出的那句话的这一轮(得是列表的最后一块)底下至少留多高:可视范围的高减去底部那道空。别的块不留(nil)
    private func room(underSentTurn turn: ChatTurns.Turn, in blocks: [ChatTurns.Block]) -> CGFloat? {
        guard turn.firstID == sentTurnID, sentTurnIsLast(in: blocks) else { return nil }
        return max(0, listHeight - Self.listBottomInset)
    }

    /// 记着的那一轮是不是列表的最后一块。只有这时留得出那份高:后面还有别的块的话,留白落不到它底下
    private func sentTurnIsLast(in blocks: [ChatTurns.Block]) -> Bool {
        sentTurnID.map { $0 == blocks.last?.firstID } ?? false
    }

    /// 贴顶的那一句换了才动视图状态(列表要重排);没换不惊动视图
    private func syncSentTurn() {
        if sentTurnID != scrollScratch.follow.sentID { sentTurnID = scrollScratch.follow.sentID }
    }

    /// 回到该在的位置:列表的最末对到可视范围的底部(发出的话为什么这样就贴在顶上,见 room(underSentTurn:in:))。
    /// 不追时、用户的手还搭在列表上时什么都不做(见 ChatScrollFollow.handIsOn)。不加动画:流式每个增量都滚,动画会抖
    private func scrollToTarget(_ proxy: ScrollViewProxy) {
        guard scrollScratch.follow.follows, !scrollScratch.follow.handIsOn(now: .now) else { return }
        scrollScratch.follow.noteScrollRequested()  // 接下来那一拍是它自己滚过去的结果,别当成用户挪的
        proxy.scrollTo(Self.listEndID, anchor: .bottom)
    }

    /// 列表的几何变了一拍:谁动的、该不该补由 ChatScrollFollow.geometryChanged 定,这里只照做
    private func geometryChanged(from old: ScrollGeometry, to new: ScrollGeometry, proxy: ScrollViewProxy) {
        if listHeight != new.containerSize.height { listHeight = new.containerSize.height }
        scrollScratch.atEnd = ChatScrollFollow.atBottom(new)
        switch scrollScratch.follow.geometryChanged(from: old, to: new, now: .now) {
        case .none, .userMoved:
            break
        case .catchUp, .realign(againLater: false):
            scrollToTarget(proxy)
        case .realign(againLater: true):
            scrollToTarget(proxy)
            correctWhenSettled(proxy)
        }
    }

    /// 窗口大小变了之后,系统后面还有几拍自己的更新;它们要是把列表带离了最末,几何那一拍不会补(认成系统的就不补)。
    /// 所以过一会儿再看一眼:还该跟、用户没在滚、还没到底,就再补一次。离屏出图里用不上它(去掉它 ChatWindowScrollTests
    /// 照样过),留着是防上屏才有的那几拍。只排一个,没触发之前不重复排
    private func correctWhenSettled(_ proxy: ScrollViewProxy) {
        guard !scrollScratch.settleCheckPending else { return }
        scrollScratch.settleCheckPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            scrollScratch.settleCheckPending = false
            let follow = scrollScratch.follow
            guard follow.follows, !follow.handIsOn(now: .now), !scrollScratch.atEnd else { return }
            scrollToTarget(proxy)
        }
    }

    // MARK: - 输入卡片

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ChatInputField(
                text: $input.draft, focusToken: input.focusToken, onSubmit: send, height: $inputHeight, menu: composerMenu)
                .frame(height: inputHeight)
                .anchorPreference(key: ComposerMenuAnchorKey.self, value: .bounds) { $0 }  // 命令弹窗按它定位
                .overlay(alignment: .topLeading) {
                    if input.draft.isEmpty {
                        Text("给 Vela 留言…")
                            .font(DesignTokens.Typography.body)  // 与输入框同一个字号(ChatInputField.font)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .padding(.top, 4)
                            .allowsHitTesting(false)
                    }
                }
            HStack(spacing: 14) {
                VoiceInputButton(voice: voice, meter: .microphone)
                if let permissions { PermissionOptionsMenu(options: permissions, isOpen: $permissionMenu.isOpen) }
                Spacer()
                sendButton
            }
        }
        .padding(.horizontal, ChatStyle.composerInset)
        .padding(.top, ChatStyle.composerTopInset)
        .padding(.bottom, 12)
        // 第 2 层(浮在玻璃上的层):与玻璃面同一种薄材质、浅一档的叠色、一圈细边,底下压着滚过的消息
        .modifier(RaisedGlassCard(radius: DesignTokens.Radius.xl))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        // 卡片连四周的空当一起接住点击与拖动(理由同顶栏)
        .contentShape(Rectangle())
    }

    private var sendButton: some View {
        ChatSendButton(enabled: canSend, hint: feed.isRunning ? "发送后插进当前这一轮,下一步就处理" : "发送", action: send)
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

/// 对话窗口列表滚动的判定(ChatScrollFollow)和它旁边的零碎(见 ChatView.scrollScratch)。引用类型放进视图状态:
/// 用户滚动时每拍都在改它,放视图状态里整个列表每拍都要重算;视图只认「贴顶的是哪一句」那一个状态(ChatView.syncSentTurn)
@MainActor
private final class ScrollScratch {
    var follow = ChatScrollFollow()
    /// 列表此刻在不在底
    var atEnd = true
    /// 已经排了一个「等系统更新完再补一次」,没触发之前不重复排
    var settleCheckPending = false
}

/// 卡片样式常量:只剩没有令牌对应的(气泡内边距、对面留的空当、控件的高);圆角、字号、白阶、细线都从 `DesignTokens` 取
enum ChatStyle {
    /// 输入卡片那一排控件的高:语音按钮、权限档选择器、发送按钮等高(DESIGN.md「浮层」)
    static let controlHeight: CGFloat = 30
    /// 消息气泡的内边距
    static let bubbleInset: CGFloat = 12
    static let bubbleVerticalInset: CGFloat = 8
    /// 气泡对面留的空当:用户的话靠右、助手回复靠左,短消息靠它看得出是哪一边说的
    static let sideGap: CGFloat = 44
    /// 输入卡片的横向与上内边距(输入框上方的命令弹窗按它们对齐卡片,见 ComposerMenuLayer)
    static let composerInset: CGFloat = 18
    static let composerTopInset: CGFloat = 14

    /// 助手回复的 markdown 主题:版式沿用 GitHub 主题(标题、列表、代码块、表格),只换掉它写死的配色——
    /// 那套配色是给白底网页设计的:正文带整块底色,代码块、表格行是近黑色,勾选框是浅灰,放到深色玻璃卡片上不是一块黑就是发白。
    /// 正文样式直接长在主题上。别改回 `markdownTextStyle(\.text)` 覆盖:`Markdown` 读的是环境里的 `theme.text`,
    /// 写在 `markdownTheme` 外层的覆盖会被它整份盖掉(2026-12-14 之前就这样静默失效,回复一直是黑底 16pt)。
    /// 每种块样式各写成一个视图(下面的 Reply 开头几个),不在这个初始化表达式里直接调库的辅助修饰符
    /// (`relativePadding`、`markdownMargin` 这些):库是 Swift 5 模式编译的,在这里直接调会报一串 Swift 6
    /// 隔离一致性警告,放进视图的 body 里就没有。
    @MainActor static let replyTheme: Theme = .gitHub
        .text {
            ForegroundColor(.primary)
            FontSize(DesignTokens.Typography.bodySize)
        }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(DesignTokens.Typography.monoSize)
            BackgroundColor(DesignTokens.Colors.fillHover)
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
            if ruled { Divider().overlay(DesignTokens.Colors.Glass.edge) }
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

/// 回复里的引用:左侧一道竖条(一粒胶囊)
private struct ReplyQuote: View {
    let label: BlockConfiguration.Label

    var body: some View {
        HStack(spacing: 0) {
            Capsule()
                .fill(DesignTokens.Colors.fillEmphasis)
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
                    FontSize(DesignTokens.Typography.monoSize)
                }
                .padding(12)
        }
        .background(DesignTokens.Colors.fillHover)  // 比气泡底(fill,6%)再亮一档,才看得出是独立的一块
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里的表格:细线边框、隔行浅底
private struct ReplyTable: View {
    let label: BlockConfiguration.Label

    var body: some View {
        label
            .fixedSize(horizontal: false, vertical: true)
            .markdownTableBorderStyle(.init(color: DesignTokens.Colors.Glass.edge))
            // 隔行同色:隔行的两档收成一档(6%),行与行靠边框分;这个接口只有「隔行」一种写法
            .markdownTableBackgroundStyle(.alternatingRows(DesignTokens.Colors.fill, DesignTokens.Colors.fill))
            .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里的分隔线:一道细线(GitHub 主题这里是一根粗横条,气泡里太重),与标题下的线一致
private struct ReplyRule: View {
    var body: some View {
        Divider()
            .overlay(DesignTokens.Colors.Glass.edge)
            .markdownMargin(top: 24, bottom: 24)
    }
}

/// 消息气泡的底:白阶填充的圆角块加一圈玻璃细边(叠在玻璃卡片上,像又叠了一层玻璃)。
private struct ChatBubble: View {
    let fill: Color

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            .fill(fill)
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1))
    }
}

/// 发送按钮(DESIGN.md「发送按钮」):与同一排的语音按钮、权限档选择器等高。
/// 有字可发时白阶提到最高;没字时底退回一档、字变灰、点不了
struct ChatSendButton: View {
    let enabled: Bool
    /// 悬停提示
    let hint: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text("发送").font(DesignTokens.Typography.bodyStrong)
                Image(systemName: "return").font(DesignTokens.Typography.iconXs)
            }
            .padding(.horizontal, 14)
            .frame(height: ChatStyle.controlHeight)
            .foregroundStyle(enabled ? Color.primary : DesignTokens.Colors.textSecondary)
        }
        .buttonStyle(CapsuleButtonStyle(fill: enabled ? DesignTokens.Colors.fillEmphasis : DesignTokens.Colors.fillHover))
        .disabled(!enabled)
        .help(hint)
        .accessibilityLabel("发送")
    }
}

/// 轮的组头(照 ZCode):一行字加一个箭头,下面一道细线;点一下展开或收起这一轮的过程
private struct HistoryHeader: View {
    let label: String
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(label)
                Image(systemName: "chevron.right")
                    .font(DesignTokens.Typography.iconXs)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .font(DesignTokens.Typography.body)
            .modifier(HoverBrightenedText())  // 悬停时字亮一档(DESIGN.md「控件的状态」)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(DesignTokens.Colors.Glass.edge).frame(height: 1) }
        .stateChangeAnimation(value: open)
        .accessibilityLabel("\(label),\(open ? "收起" : "展开")这一轮的过程")
    }
}

/// 过程里连着的一串工具调用(照 ZCode):组头是图标加个数,点开才见每一行,左边一条竖线串着。
/// 箭头平时不露,指针移上去或展开时才出来
private struct ToolGroup: View {
    let messages: [ChatFeed.Message]
    let categories: [ChatToolCategory]
    /// 这一轮做完了:组头的个数带「已」
    let done: Bool
    let open: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                // 组头只有内容那么宽(照 ZCode),箭头紧跟在文字后面
                HStack(spacing: 8) {
                    Image(systemName: ChatToolCategory.symbol(for: categories))
                        .font(DesignTokens.Typography.iconSm)
                        .frame(width: 16)
                    Text(ChatToolCategory.summary(of: categories, done: done))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(DesignTokens.Typography.iconXs)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .opacity(open || hovering ? 1 : 0)
                }
                .font(DesignTokens.Typography.body)
                // 悬停时字亮一档,与轮的组头(HoverBrightenedText)同一个视觉与时长;箭头也要跟着 hovering 走,所以这里自己留状态、没用那个修饰符
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .microInteractionAnimation(value: hovering)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            if open {
                HStack(alignment: .top, spacing: 0) {
                    Rectangle().fill(DesignTokens.Colors.Glass.edge).frame(width: 1)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(messages) { message in
                            if case .tool(_, let name, let summary, let status) = message.kind {
                                ToolLine(name: name, summary: summary, status: status).id(message.id)
                            }
                        }
                    }
                    .padding(.leading, 12)
                }
                .padding(.leading, 7)
                .padding(.top, 8)
            }
        }
        .stateChangeAnimation(value: open)
    }
}
/// 主 Agent 等放行时出放行条(挂在主 Agent 名下的那一张),不然是「进行中」的三个点。
/// 没接放行中心(任务卡上不出按钮的装配)只有三个点
private struct MainApprovalIndicator: View {
    let approvals: TaskCardApprover?

    var body: some View {
        if let approvals {
            MainApprovalBar(approvals: approvals)
        } else {
            TypingIndicator()
        }
    }
}

/// 观察放行中心:主 Agent 名下挂着放行就出放行条,挂出来、收回去都跟着变
private struct MainApprovalBar: View {
    @ObservedObject var approvals: TaskCardApprover

    var body: some View {
        if approvals.pending.contains(where: { $0.taskID == AgentProfile.mainID }) {
            ApprovalBar(taskID: AgentProfile.mainID, indent: 0, approvals: approvals)
        } else {
            TypingIndicator()
        }
    }
}

/// 进行中:三个跳动的小点,装在助手一侧的小气泡里。
private struct TypingIndicator: View {
    // 系统开了「减少动态效果」:三个点不跳,静态地亮着(DESIGN.md「动效」)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if reduceMotion {
                    dots(lit: [0, 1, 2])
                } else {
                    TimelineView(.animation(minimumInterval: 0.15)) { context in
                        dots(lit: [Int(context.date.timeIntervalSinceReferenceDate / 0.3) % 3])
                    }
                }
            }
            .accessibilityLabel("进行中")
            Spacer(minLength: ChatStyle.sideGap)
        }
    }

    /// `lit` 是此刻亮着的那些点的序号
    private func dots(lit: [Int]) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { index in
                // 三个点的两档明暗:动画的相位,静态时三个都取亮的那档;不在白阶刻度里(DESIGN.md 没给这处令牌)
                Circle()
                    .fill(Color.white.opacity(lit.contains(index) ? 0.75 : 0.30))
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, ChatStyle.bubbleInset)
        .padding(.vertical, 11)
        .background(ChatBubble(fill: DesignTokens.Colors.fill))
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
                        .font(DesignTokens.Typography.body)
                        .multilineTextAlignment(.leading)  // 气泡靠右,气泡里的字逐行靠左
                        .textSelection(.enabled)
                        .padding(.horizontal, ChatStyle.bubbleInset)
                        .padding(.vertical, ChatStyle.bubbleVerticalInset)
                        .background(ChatBubble(fill: DesignTokens.Colors.fillActive))
                    if source == .voice {
                        Label("语音", systemImage: "mic.fill")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.tertiary)
                    }
                    if let mark {
                        Label(Self.markText(mark), systemImage: mark == .unprocessed ? "exclamationmark.circle" : "clock")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        case .assistant(let text) where isDraft:
            assistantBubble(
                Text(text)
                    .font(DesignTokens.Typography.body)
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
                    .font(DesignTokens.Typography.label)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if mark == .unprocessed {
                    Label("未处理", systemImage: "exclamationmark.circle")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        case .notice(let text):
            Text(text)
                .font(DesignTokens.Typography.bodyStrong)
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
        case .phone: "iphone"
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
                .background(ChatBubble(fill: DesignTokens.Colors.fill))
            Spacer(minLength: ChatStyle.sideGap)
        }
    }
}

/// 工具调用:一张紧凑的调用卡——状态、工具名、参数一句话;失败时附原因。
private struct ToolLine: View {
    let name: String
    let summary: String
    let status: ChatFeed.ToolStatus
    // 系统开了「减少动态效果」:转圈换成静态的省略号(DESIGN.md「动效」)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                icon.frame(width: 14)
                Text(name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if !summary.isEmpty {
                    Text(summary)
                        .font(DesignTokens.Typography.monoCaption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if case .failed(let detail) = status {
                Text(detail).foregroundStyle(DesignTokens.Colors.red).lineLimit(3)
                    .padding(.leading, 20)
            }
        }
        .font(DesignTokens.Typography.monoCaption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(DesignTokens.Colors.fill))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            .strokeBorder(DesignTokens.Colors.Glass.edge, lineWidth: 1))
    }

    @ViewBuilder
    private var icon: some View {
        switch status {
        case .running:
            if reduceMotion {
                Image(systemName: "ellipsis").font(DesignTokens.Typography.iconXs)
            } else {
                ProgressView().controlSize(.mini)
            }
        case .ok: Image(systemName: "checkmark").foregroundStyle(DesignTokens.Colors.green)
        case .failed: Image(systemName: "xmark").foregroundStyle(DesignTokens.Colors.red)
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
