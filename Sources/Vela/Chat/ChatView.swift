import AgentCore
import MarkdownUI
import Session
import StatusSurface
import SwiftUI
import Transcriber

/// 对话窗口内容(ADR-0021):玻璃圆角卡片(全应用同一张玻璃方子,见 GlassCard)。消息列表铺满整张卡片,按轮排——
/// 过程收在组头下,只留最终回复(第 8、9 条);顶栏与输入卡片浮在列表上,消息滚过时从两者底下穿过:
/// 滚到顶栏底下的一路变淡、糊开(BarFade);输入卡片是浮起来的一张系统玻璃(RaisedGlassCard),压在底下的消息糊着透上来。
/// 回车发送、⇧回车换行。窗口本身透明无边框外观,玻璃底与圆角由 GlassCard 画,阴影系统跟着卡片轮廓画。
struct ChatView: View {
    @ObservedObject var feed: ChatFeed
    @ObservedObject var input: ChatInputModel
    /// 置顶开关(ADR-0021 第 7 条):右上角的置顶按钮显示并切换,层级由窗口控制器落
    @ObservedObject var pin: ChatPinModel
    let voice: ChatVoiceInput
    let onSend: (String, [InputAttachment], DraftPointingBatch?) -> Void
    /// 审批卡上的放行、任务卡上的停止与读步骤全文(组装根接线;默认不出按钮)
    var taskActions: ChatTaskActions = .inert
    /// 输入框下方的权限档菜单(ADR-0025;组装根接线,不给就不出)
    var permissions: PermissionOptions?
    /// 输入框的「/ 与 $ 命令弹窗」(窗口控制器持有;不给就不出;接线在 ComposerMenuHookup)
    var composerMenu: ComposerMenuModel?
    /// 输入卡片底排的模型与思考强度(组装根接线;不给就不出)
    var modelInfo: ComposerModelInfo?
    /// 各轮计时的共享对象(组装根接线):窗口与远程适配器读同一份,组头才对得上(ADR-0036)
    var clocks: TurnClockMonitor = TurnClockMonitor()
    /// 会话附件目录里一张图的位置(名字、会话编号;组装根接线)
    var attachmentImage: (String, String) -> URL? = { _, _ in nil }
    /// 缩略图点开大图(窗口控制器持有;不给就不开)
    var gallery: AttachmentGallery?

    /// 各轮的过程展开还是收起:只记用户点过的;没点过的按默认——跑完的收起,还在跑或没有最终回复的摊开
    @State private var historyOverrides: [Int: Bool] = [:]
    /// 展开着的工具组(按组里第一条消息的号)、点开着的工具行(按那条消息的号)
    @State private var openGroups: Set<Int> = []
    @State private var openTools: Set<Int> = []
    /// 列表往哪儿滚(发出的话贴顶、该在的位置保持住;逻辑在 ChatScrollFollow)。视图的代码只读得到「贴顶的是哪一句」:
    /// 用户滚动时每一拍都在变的那些(这一回从哪儿开始、谁刚动过列表……)不进视图状态,放 ScrollScratch
    @State var sentTurnID: Int?
    /// 列表可视范围的高:顶栏底下那段过渡的末尾到输入卡片上沿。只在窗口大小变了的时候才变——视图状态一变整个列表都要重算
    @State var listHeight: CGFloat = 0
    @State var scrollScratch = ScrollScratch()
    /// 审批卡比输入卡片高出多少(没有审批就是 0):列表末尾多留这么多空,最末一条才滚得到卡的上方。
    /// 留在内容里、不算进底部的安全区:窗口最小时顶栏加上它比窗口还高,输入卡片会被挤下去,卡跟着错位
    @State var coverOverhang: CGFloat = 0
    /// 底排的下拉单(权限档、模型):开着哪一张、键盘高亮在第几行。单子本身挂在这一层(见 ComposerSelectorHookup)
    @State private var selectorMenu = SelectorMenuState()

    var body: some View {
        ScrollViewReader { proxy in
            // 指示条与「回到最新」最先盖上去:下面的下拉单、命令弹窗、拖放提示、审批卡都在它们上面
            messageList(proxy)
                .overlayPreferenceValue(ComposerCardAnchorKey.self) { railLayer($0, proxy: proxy) }
                .overlayPreferenceValue(ComposerCardAnchorKey.self) { latestLayer($0, proxy: proxy) }
        }
        .environment(\.attachmentGallery, gallery)
        .modifier(ComposerSelectorHookup(menu: $selectorMenu, permissions: permissions, modelInfo: modelInfo, input: input))
        .modifier(ComposerMenuHookup(model: composerMenu, permissionMenuOpen: permissions.map { _ in $selectorMenu.open.isOpen(.permission) }))
        .modifier(ApprovalCoverHookup(approvals: taskActions.approvals, tasks: feed.tasks, voice: voice,
                                      parkedWords: { parkedWords() }, overhang: $coverOverhang) {
                composerMenu?.close()
                selectorMenu.open = nil
            })
        .overlay {
            if input.isDropTargeted { DropHint().transition(.opacity) }
        }
        .microInteractionAnimation(value: input.isDropTargeted)
        // 窗口级的大卡:第 1 层玻璃面,窗口透明的阴影交给系统(castsShadow: false)
        .modifier(GlassCard(radius: DesignTokens.Radius.window, castsShadow: false))
        // GlassCard 只画底:滚过的消息内容自己裁进圆角
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.window, style: .continuous))
        .frame(minWidth: 360, minHeight: 360)
        .ignoresSafeArea() // 内容铺进隐藏的标题栏区域,卡片顶边贴窗口顶边
        // 计时归共享对象(TurnClockMonitor)管:它订阅列表自己 track,这里只读;窗口不开也照常量
    }

    /// 卡挂着时还没读的用户的话(最近一句),给审批卡的提示行(ADR-0060:卡只能按掉):从消息列表倒着找
    /// 第一条还标着「待处理」的用户的话,没有就 nil。包成闭包传给 ApprovalCoverHookup——
    /// 只在审批卡真的挂着时才算,不在 body 每次刷新都遍历消息
    private func parkedWords() -> String? {
        for message in feed.messages.reversed() {
            guard message.mark == .pending, case .user(let text, _) = message.kind else { continue }
            return text
        }
        return nil
    }

    // MARK: - 顶部身份栏

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            if let usage = feed.contextUsage { ContextGauge(usage: usage) }
            Spacer(minLength: 0)
            pinButton
        }
        .padding(.leading, CardWindowKeys.contentLeading) // 左上角是系统的关闭键
        .padding(.trailing, 20)
        // 这一行的竖向中线对齐系统的关闭键
        .padding(.top, CardWindowKeys.keyCenterY - Self.iconButtonHit / 2)
        .padding(.bottom, 8)
        // 顶栏是一个容器:只剩置顶一件时,读屏的框别并成整条顶栏
        .accessibilityElement(children: .contain)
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
        .foregroundStyle(pin.isPinned ? Color.primary : SurfaceColors.secondaryText)
        .help(pin.isPinned ? "取消置顶" : "置顶:浮在其他窗口前面")
        .accessibilityLabel(pin.isPinned ? "取消置顶" : "置顶对话窗口")
    }

    // MARK: - 消息列表

    private func messageList(_ proxy: ScrollViewProxy) -> some View {
        let blocks = ChatTurns.blocks(messages: feed.messages, isRunning: feed.isRunning)
        return ScrollView {
            VStack(spacing: 0) {
                // 间距长在每一块自己的顶上,不交给 LazyVStack:一步跳过一大段没排过的行时,它会多算一份 spacing,
                // 列表凭空高出一截、底下的行跟着错位(2026-12-24 量过:16 轮的对话真高 2510,算成 2522)
                LazyVStack(alignment: .leading, spacing: 0) {
                    if feed.messages.isEmpty {
                        Text("在下面打字,或按住 Agent 热键说话。\n语音和文字在同一条对话里。")
                            .font(DesignTokens.Typography.body)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(SurfaceColors.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40 + Self.listSpacing)
                    }
                    // 按轮排(照 ZCode):一句输入开一轮,过程收在组头下,只留最终回复露在外面
                    ForEach(blocks, id: \.id) { block in
                        switch block {
                        case .loose(let messages):
                            ForEach(messages) { message in row(message).padding(.top, Self.listSpacing) }
                        case .turn(let turn):
                            let anchor = MessageRailAnchor(model: scrollScratch.rail, turn: turn.firstID)
                            if let room = room(underSentTurn: turn, in: blocks) {
                                // 发出的那句话的这一轮:底下留出可视范围剩下的高,它才贴得到顶上。列表始终对齐到最末,
                                // 所以回复没写满一屏时这一轮的顶正好在可视范围的顶上、列表不动;写满了这一轮高出可视范围,就跟着底走。
                                // 「进行中」那一行也收进来:它和这一轮一起算有没有写满
                                VStack(alignment: .leading, spacing: 0) {
                                    turnBody(turn)
                                    if feed.isRunning { runningIndicator.padding(.top, Self.listSpacing) }
                                }
                                .frame(minHeight: room, alignment: .top)
                                .background(anchor) // 指示条按它认这一轮排在哪儿
                                .padding(.top, Self.listSpacing)
                            } else {
                                turnBody(turn).background(anchor).padding(.top, Self.listSpacing)
                            }
                        }
                    }
                    if feed.isRunning, !sentTurnIsLast(in: blocks) { runningIndicator.padding(.top, Self.listSpacing) }
                }
                .padding(.top, -Self.listSpacing) // 第一块顶上不留
                .padding(.horizontal, 18)
                .padding(.bottom, Self.listBottomInset + coverOverhang) // 滚到底时,最后一条消息与输入卡片(盖着时是审批卡)之间留一道空
                .background(ScrollGlideAnchor(glide: scrollScratch.glide))
                // 列表的最末:跟底时滚到它,底部那道空才留在可视范围里。它包在按需排版的列表外面、总在,不用等哪个块排出来
                Color.clear.frame(width: 0, height: 0).id(Self.listEndID)
            }
        }
        .scrollIndicators(.automatic)
        // 顶栏没有自己的底:消息滚到它下面时自己一路变淡、糊开。顶栏放在过渡的外面,不跟着变淡
        .modifier(BarFade())
        .safeAreaInset(edge: .top, spacing: 0) { header }
        // 输入卡片浮在列表上:消息照常滚到它下面,隔着卡片的玻璃糊着透上来(见 inputCard)
        .safeAreaInset(edge: .bottom, spacing: 0) { inputCard }
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in geometryChanged(from: old, to: new, proxy: proxy) }
        .onChange(of: feed.messages) { old, new in
            if followMessages(from: old, to: new, proxy: proxy) {
                historyOverrides = [:] // 换了一场对话:行号从头排,上一场里点开着的那几轮在这儿是别的轮
                openGroups = []
                openTools = []
            }
        }
        .onChange(of: feed.isRunning) { scrollToTarget(proxy) }
        .onAppear {
            stopGlide()
            scrollScratch.follow.reappeared()
            scrollToTarget(proxy)
        }
    }

    /// 跑着的时候这一轮末尾的那一行「进行中」。主 Agent 在等放行时也是它:要答的在审批卡上(ApprovalCover)
    private var runningIndicator: some View { TypingIndicator() }

    /// 消息列表的一行。任务卡只拿自己那张卡的数据:别的卡变了,普通消息行与其他卡不跟着重算
    @ViewBuilder
    private func row(_ message: ChatFeed.Message) -> some View {
        if case .task(let taskID) = message.kind {
            TaskCardRow(taskID: taskID, entry: feed.tasks[taskID], actions: taskActions, offersApproval: false,
                        kinship: TaskLineageCache.shared.kinship(taskID, in: feed.tasks),
                        onExpansionChange: { key, open in toggleHistory(key, open: open) })
                .id(message.id)
        } else if let text = ActivityText(tool: message.kind) {
            toolRow(message, text).id(message.id)
        } else {
            ChatRow(kind: message.kind, mark: message.mark, time: message.time, isDraft: message.id == feed.draftID,
                    attachments: attachments(of: message),
                    actions: MessageActions.forRow(message, isPinned: message.id == pinnedID))
                .modifier(SentEntranceEffect(entrance: scrollScratch.glide.entrance, messageID: message.id))
                .id(message.id)
        }
    }

    /// 列表里最后一条写完的话(带时刻的那条):它的复制常显,其余悬停才出(ADR-0059 第一批)
    private var pinnedID: Int? { MessageActions.pinnedID(in: feed.messages, draftID: feed.draftID) }

    private func attachments(of message: ChatFeed.Message) -> [MessageAttachmentDisplay] {
        message.attachments.enumerated().map { index, attachment in
            var shown = MessageAttachmentDisplay(attachment) { name in
                feed.conversationID.flatMap { attachmentImage(name, $0) }
            }
            shown.place = .message(conversation: feed.conversationID, message: message.id, index: index)
            shown.sentAt = message.time
            return shown
        }
    }

    /// 主 Agent 自己的一次工具调用:与任务卡的步骤同一套行,点开从这场对话的记录里读
    private func toolRow(_ message: ChatFeed.Message, _ text: ActivityText) -> some View {
        TaskStepLine(text: text, journalID: feed.conversationID, callID: message.toolCallID, actions: taskActions,
                     open: openTools.contains(message.id)) { toggleTool(message.id) }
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
                    if historyOpen(turn) { historyChunk(messages, openEnd: turn.isOpenEnd(at: index)) }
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
    /// 工具组与工具行自己的开合记号(openGroups、openTools)不动:再点开这一轮时它们照旧是开着的
    private func historyClosed(of turn: ChatTurns.Turn) {
        toggleHistory("turn-\(turn.firstID)", open: false)
        for case .history(let messages) in turn.items {
            for case .group(let group, _, _) in ChatToolGroups.items(in: messages) where openGroups.contains(group[0].id) {
                toggleHistory("group-\(group[0].id)", open: false)
            }
            for message in messages where openTools.contains(message.id) { toggleHistory("tool-\(message.id)", open: false) }
        }
    }

    /// 一段过程:连着的工具调用合成一组(点开才见每一行),其余各占一行。`openEnd`:这一段还会接着长,末尾那组没闭合
    @ViewBuilder
    private func historyChunk(_ messages: [ChatFeed.Message], openEnd: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(ChatToolGroups.items(in: messages, openEnd: openEnd), id: \.id) { item in
                switch item {
                case .row(let message):
                    row(message)
                case .group(let messages, _, let closed):
                    ToolGroup(messages: messages, closed: closed, open: openGroups.contains(messages[0].id)) {
                        toggleGroup(messages[0].id)
                    } row: { message in row(message) }
                }
            }
        }
    }

    /// 点开一轮的过程、一个工具组、一张任务卡是用户在看历史:列表停住,展开出来的内容才出现在组头的下面;
    /// 全收起来之后接着追(见 ChatScrollFollow.historyOpened)。`key` 是这一处的记号
    private func toggleHistory(_ key: String, open: Bool) {
        if open { scrollScratch.follow.historyOpened(key) } else { scrollScratch.follow.historyClosed(key, foldingUntil: Disclosure.end) }
    }

    private func toggleGroup(_ firstID: Int) {
        toggleHistory("group-\(firstID)", open: !openGroups.contains(firstID))
        openGroups = openGroups.symmetricDifference([firstID])
    }

    private func toggleTool(_ id: Int) {
        toggleHistory("tool-\(id)", open: !openTools.contains(id))
        openTools = openTools.symmetricDifference([id])
    }

    /// 图标按钮(置顶)的点击区(DESIGN.md「图标按钮」:28pt)
    private static let iconButtonHit: CGFloat = 28

    /// 列表里行与块的间距
    private static let listSpacing: CGFloat = 12
    /// 滚到底时,最后一条消息与输入卡片之间留的空(DESIGN.md「卡的留白」:窗口级大卡的列表底 10–12)
    static let listBottomInset: CGFloat = 10
    /// 列表最末那个看不见的记号的标识;与块的标识(「turn-」「loose-」开头)不会撞
    static let listEndID = "list-end"

    // MARK: - 输入卡片

    /// 有审批在等时审批卡盖在它上面:它自己隐去(玻璃是半透明的,不隐去两张卡的字会搅在一起),不销毁——
    /// 草稿、光标、录音都留着(正在录音时审批卡上另出一粒停止按钮,卡底亮着同一片光)
    private var inputCard: some View {
        WaitingApprovals(approvals: taskActions.approvals) { waiting in
            inputCard(isCovered: !waiting.isEmpty)
        }
    }

    private func inputCard(isCovered: Bool) -> some View {
        ComposerCard(input: input, voice: voice, permissions: permissions, composerMenu: composerMenu, modelInfo: modelInfo,
                     openSelector: $selectorMenu.open, approvals: taskActions.approvals,
                     isRunning: feed.isRunning, isCovered: isCovered, onSend: onSend)
    }
}

/// 输入卡片:输入框,底下一排附件、权限档、模型与强度、话筒与发送。对话窗口与设置里的「界面预览」画的是同一张
struct ComposerCard<V: VoiceInputSource>: View {
    @ObservedObject var input: ChatInputModel
    @ObservedObject var voice: V
    let permissions: PermissionOptions?
    var composerMenu: ComposerMenuModel?
    var modelInfo: ComposerModelInfo?
    /// 底排开着哪一张下拉单
    @Binding var openSelector: ComposerSelector?
    var approvals: TaskCardApprover?
    /// 这一轮还在跑(发送按钮的悬停提示不一样)
    let isRunning: Bool
    /// 审批卡盖着
    let isCovered: Bool
    /// 麦克风电平(默认真麦克风),给卡底上的那片光
    var voiceLevel: () -> Float = { AudioLevelMeter.microphone.level }
    let onSend: (String, [InputAttachment], DraftPointingBatch?) -> Void
    @State private var inputHeight: CGFloat = 26
    /// 输入法正在组字:草稿还是空的,但屏上已经有字了
    @State private var isComposing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !input.pointed.isEmpty || !input.attachments.isEmpty || input.showsReceiving { ComposerAttachmentStrip(input: input) }
            ChatInputField(text: $input.draft, focusToken: input.focusToken, onSubmit: send, height: $inputHeight, menu: composerMenu,
                           isCovered: isCovered, attachmentInput: input, isComposing: $isComposing)
                .frame(height: inputHeight)
                .overlay(alignment: .topLeading) {
                    if input.draft.isEmpty, !isComposing {
                        Text("给 Vela 留言…")
                            .font(DesignTokens.Typography.body) // 与输入框同一个字号(ChatInputField.font)
                            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                            .padding(.leading, 5)
                            .padding(.top, 4)
                            .allowsHitTesting(false)
                    }
                }
            HStack(spacing: DesignTokens.Spacing.sm) {
                AttachmentButton { input.pickFiles() }
                // 「指点」(ADR-0049 第二轮真机反馈):点一下进入——窗口收起,桌面浮出工具胶囊。
                // 录音中不禁用
                PointingButton { input.startPointing() }
                // 剩下的宽归这两粒,放不下各自少写一点;模型先让
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if let permissions {
                        PermissionOptionsMenu(options: permissions, isOpen: $openSelector.isOpen(.permission)).layoutPriority(1)
                    }
                    if let modelInfo { ComposerModelSelector(info: modelInfo, isOpen: $openSelector.isOpen(.model)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ComposerVoiceSendButton(voice: voice, canSend: canSend,
                                        sendHint: isRunning ? "发送后插进当前这一轮,下一步就处理" : "发送(回车)", send: send)
            }
            .modifier(ClickGrace(id: isCovered, settled: true)) // 刚揭开时:「允许」上连点的第二下别落到「发送」上
        }
        .padding(.horizontal, ChatStyle.composerInset)
        .padding(.top, ChatStyle.composerTopInset)
        .padding(.bottom, ChatStyle.composerBottomInset)
        // 录音时的光(DESIGN.md「录音时的光」):亮在卡的底上、玻璃之上、内容之下,铺满整张卡连内边距一起;
        // 盖着审批卡时这张不亮,由审批卡亮
        .background {
            if isGlowing { RecordingGlow(level: voiceLevel).transition(.opacity) }
        }
        .stateChangeAnimation(value: isGlowing)
        // 第 2 层(浮在玻璃上的层):系统玻璃,底下压着滚过的消息
        .modifier(RaisedGlassCard())
        .opacity(isCovered ? 0 : 1)
        .allowsHitTesting(!isCovered)
        .accessibilityHidden(isCovered)
        .anchorPreference(key: ComposerCardAnchorKey.self, value: .bounds) { $0 } // 命令弹窗、底排的下拉单与审批卡按它定位
        .padding(.horizontal, ChatStyle.composerMargin)
        .padding(.bottom, ChatStyle.composerMargin)
        // 卡片连四周的空当一起接住点击与拖动(理由同顶栏)
        .contentShape(Rectangle())
    }

    /// 录音中且没被审批卡盖着:光亮在输入卡片的底上;盖着时由审批卡亮
    private var isGlowing: Bool { voice.phase == .recording && !isCovered }

    private var canSend: Bool {
        let hasText = !input.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (hasText || !input.attachments.isEmpty) && input.pendingIntakes == 0
    }

    private func send() {
        let text = input.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend else { return }
        // 有审批在等就不发。输入框盖着时本来收不到回车,这里管的是审批刚来、界面还没换过来的那一拍
        guard approvals?.pending.isEmpty != false else { return }
        // 指向的图随这条消息当附件发出(ADR-0049 第三轮真机反馈):排在用户选的文件后面,不占附件上限
        let attachments = input.attachments.map(\.attachment) + input.pointed.compactMap(\.attachment)
        let pointing = input.pointingBatch
        input.handOverBatch() // 发送经窗口控制器把草稿批交给控制器收尾(卸装填、收覆盖窗、清记号;要在清号之前,ADR-0049)
        input.draft = ""
        input.attachments = []
        input.clearPointing() // 发出即清,不退回(与附件同口径,ADR-0049);存下的附件文件随消息走,这里不删
        onSend(text, attachments, pointing)
    }
}

/// 卡片样式常量:只剩没有令牌对应的(气泡内边距、对面留的空当、控件的高);圆角、字号从 `DesignTokens` 取,颜色从 `SurfaceColors` 取
enum ChatStyle {
    /// 输入卡片那一排控件的高:附件按钮、权限档选择器、话筒与发送的组合按钮等高(DESIGN.md「浮层」)
    static let controlHeight: CGFloat = 30
    /// 消息气泡的内边距
    static let bubbleInset: CGFloat = 12
    static let bubbleVerticalInset: CGFloat = 8
    /// 气泡对面留的空当:用户的话靠右、助手回复靠左,短消息靠它看得出是哪一边说的
    static let sideGap: CGFloat = 44
    /// 输入卡片离窗口左、右、下三边的空;从它弹出的下拉单离窗口顶边也至少留这么多
    static let composerMargin = DesignTokens.Spacing.md
    /// 输入卡片的内边距,盖在它上面的审批卡同它(弹窗里的行按横向这一档与卡片里的控件左缘对齐,见 ComposerPopup)
    static let composerInset: CGFloat = 18
    static let composerTopInset: CGFloat = 14
    static let composerBottomInset: CGFloat = 12

    /// 助手回复的 markdown 主题:版式沿用 GitHub 主题(标题、列表、代码块、表格),只换掉它写死的配色——
    /// 那套配色是给白底网页设计的:正文带整块底色,代码块、表格行是近黑色,勾选框是浅灰,放到玻璃卡片上不是一块黑就是发白。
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
            BackgroundColor(SurfaceColors.fillHover)
        }
        .link { // 主题写死的链接蓝压在气泡上不到 4.5 比 1:字用主色,靠下划线认(DESIGN.md「字不染色」)
            ForegroundColor(SurfaceColors.text)
            UnderlineStyle(.single)
        }
        .heading1 { ReplyHeading(label: $0.label, size: .em(2)) }
        .heading2 { ReplyHeading(label: $0.label, size: .em(1.5)) }
        .heading6 { ReplyHeading(label: $0.label, size: .em(0.85), tint: SurfaceColors.secondaryText, ruled: false) }
        .blockquote { ReplyQuote(label: $0.label) }
        .codeBlock { ReplyCodeBlock(label: $0.label, content: $0.content) }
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
            if ruled { Divider().overlay(SurfaceColors.edge) }
        }
    }
}

/// 回复里任务列表的勾选框:颜色跟着正文走
private struct ReplyTaskMarker: View {
    let isCompleted: Bool

    var body: some View {
        Image(systemName: isCompleted ? "checkmark.square.fill" : "square")
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(SurfaceColors.secondaryText)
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
                .fill(SurfaceColors.fillEmphasis)
                .relativeFrame(width: .em(0.2))
            label
                .markdownTextStyle { ForegroundColor(SurfaceColors.secondaryText) }
                .relativePadding(.horizontal, length: .em(1))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 回复里的代码块:圆角浅底,长了横向滚动。停到块上时右上角浮出一枚复制,只复制代码本身
/// (不带 ```;ADR-0059 第一批)
private struct ReplyCodeBlock: View {
    let label: CodeBlockConfiguration.Label
    /// 代码原文,复制按钮只复制它
    var content: String
    /// 停到块上:复制按钮才浮出。状态记在块自己的视图里
    @State private var hovering = false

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
        .scrollFade(.horizontal)
        .background(SurfaceColors.fillHover) // 比气泡底(fill)再实一档,才看得出是独立的一块
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        .markdownMargin(top: 0, bottom: 16)
        .overlay(alignment: .topTrailing) {
            if hovering {
                CodeBlockCopyButton(code: content)
                    .padding(DesignTokens.Spacing.xs)
                    .transition(.opacity)
            }
        }
        .microInteractionAnimation(value: hovering)
        .onHover { hovering = $0 }
    }
}

/// 回复里的表格:细线边框、隔行浅底
private struct ReplyTable: View {
    let label: BlockConfiguration.Label

    var body: some View {
        label
            .fixedSize(horizontal: false, vertical: true)
            .markdownTableBorderStyle(.init(color: SurfaceColors.edge))
            // 隔行同色:隔行的两档收成一档,行与行靠边框分;这个接口只有「隔行」一种写法
            .markdownTableBackgroundStyle(.alternatingRows(SurfaceColors.fill, SurfaceColors.fill))
            .markdownMargin(top: 0, bottom: 16)
    }
}

/// 回复里的分隔线:一道细线(GitHub 主题这里是一根粗横条,气泡里太重),与标题下的线一致
private struct ReplyRule: View {
    var body: some View {
        Divider()
            .overlay(SurfaceColors.edge)
            .markdownMargin(top: 24, bottom: 24)
    }
}

/// 消息气泡的底:填充的圆角块加一圈细边(叠在玻璃卡片上,像又叠了一层玻璃)。
struct ChatBubble: View {
    let fill: Color

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            .fill(fill)
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(SurfaceColors.edge, lineWidth: 1))
    }
}

/// 进行中:三个跳动的小点,装在助手一侧的小气泡里。
private struct TypingIndicator: View {
    // 系统开了「减少动态效果」:三个点不跳,静态地亮着(DESIGN.md「动效」)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 亮着的那个点多久换一个
    private static let beat: TimeInterval = 0.3

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if reduceMotion {
                    dots(lit: [0, 1, 2])
                } else {
                    OnScreenTimeline(interval: Self.beat) { date in
                        dots(lit: [Int((date.timeIntervalSinceReferenceDate / Self.beat).rounded()) % 3])
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("进行中")
            Spacer(minLength: ChatStyle.sideGap)
        }
    }

    /// `lit` 是此刻亮着的那些点的序号
    private func dots(lit: [Int]) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<3, id: \.self) { index in
                // 三个点的两档明暗:动画的相位,静态时三个都取实的那档;不在填充的刻度里(DESIGN.md 没给这处令牌)
                Circle()
                    .fill(SurfaceColors.text.opacity(lit.contains(index) ? 0.75 : 0.30))
                    .frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, ChatStyle.bubbleInset)
        .padding(.vertical, 11)
        .background(ChatBubble(fill: SurfaceColors.fill))
    }
}

/// 一条消息的排版:两边都是气泡——用户的话靠右(气泡里的字逐行靠左),助手回复靠左;工具调用是卡片,提示弱化。
struct ChatRow: View {
    let kind: ChatFeed.Kind
    /// 插队标记(ADR-0024 4.7 第 2 条):待处理 / 未处理;启动期入口攒着的:待发送
    var mark: ChatFeed.InputMark?
    /// 写在下面的时刻;不写的为 nil
    var time: Date?
    /// 正在流式写入:先用纯文本(每个增量都重新解析 markdown 太重),完整回复到来再渲染
    var isDraft = false
    var days: DayClock = .shared
    /// 用户这句话带的附件,排在气泡上方
    var attachments: [MessageAttachmentDisplay] = []
    /// 这条消息的动作(第一批只有复制,ADR-0059);别的行不给
    var actions: MessageActions?

    /// 鼠标停在这条消息上(整行都算):动作才亮。状态记在这一行自己的视图里,不进 ChatView 的状态
    @State private var hovering = false
    /// 附注那一行的宽:复制按钮挂在时间之后隔 8pt,量出来才知道挂在哪儿
    @State private var footnoteWidth: CGFloat = 0

    var body: some View {
        switch kind {
        case .user(let text, let source):
            UserMessageRow(text: text, source: source, attachments: attachments, mark: mark, time: time, days: days, actions: actions)
        case .assistant(let text) where isDraft:
            assistantBubble(
                Text(text)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(SurfaceColors.secondaryText))
        case .assistant(let text):
            assistantBubble(
                Markdown(text)
                    .markdownTheme(ChatStyle.replyTheme)
                    // 不加载任何图片:回复可能被屏幕内容诱导出带外传数据的图片地址,一渲染就会联网
                    .markdownImageProvider(NoImageProvider())
                    .markdownInlineImageProvider(NoInlineImageProvider())
                    .textSelection(.enabled))
        case .tool, .task:
            EmptyView() // 工具行与任务卡在列表那一层直接画(见 row(_:))
        case .eventLabel(let title, let source):
            HStack(alignment: .lastTextBaseline, spacing: 0) {
                Label("\(source.labelName) · \(title)", systemImage: Self.icon(for: source))
                    .font(DesignTokens.Typography.label)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .lineLimit(2)
                // 时间接在标题后面,「未处理」再接在时间后面:它出现时前面的不挪
                if let time {
                    FootnoteDot().footnoteStyle()
                    Text(days.label(time)).footnoteStyle()
                }
                if let mark, mark == .unprocessed {
                    FootnoteDot().footnoteStyle()
                    MessageMark(mark: mark).footnoteStyle()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
        case .notice(let text):
            Text(text)
                .font(DesignTokens.Typography.bodyStrong)
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }

    private static func icon(for source: ChatFeed.Source) -> String {
        switch source {
        case .voice: "mic.fill"
        case .text: "keyboard"
        case .phone: "iphone"
        case .webhook: "link"
        case .schedule: "clock"
        case .plugin: "puzzlepiece.extension"
        case .task: "checklist"
        }
    }

    /// 复制按钮此刻亮不亮:给了动作,而且悬停着或常显(最后一条写完的)。正在写的回复没有
    private var showsActions: Bool {
        guard let actions, !isDraft, time != nil else { return false }
        return actions.pinned || hovering
    }

    /// 复制整条消息:回复是 Markdown 原文加富文本两种口味,一起放进剪贴板(ADR-0059 第一批)
    private func copyMessage() {
        guard let actions, let payload = MessageCopy.payload(for: kind) else { return }
        actions.write(payload.plain, payload.rich)
    }

    /// 助手一侧的气泡:靠左,内容短就贴着内容,长了最宽到给对侧留出空当为止;时间在下面靠左,没写完先占着位置
    private func assistantBubble(_ content: some View) -> some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                content
                    .padding(.horizontal, ChatStyle.bubbleInset)
                    .padding(.vertical, ChatStyle.bubbleVerticalInset)
                    .background(ChatBubble(fill: SurfaceColors.fill))
                if isDraft {
                    MessageFootnote.placeholder
                } else if time != nil {
                    MessageFootnote(time: time, days: days)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { footnoteWidth = $0 }
                }
            }
            Spacer(minLength: ChatStyle.sideGap)
        }
        .accessibilityElement(children: .combine)
        // 复制按钮挂在「念成一项」的范围外(overlay 在 combine 之后接,不属于里面):读屏把它单独挪到、单独按,
        // 不并进消息里。按钮叠在行的外侧、时间之后隔 8pt,上下各超出约 3 点,出与不出这一行的高度不变
        .overlay(alignment: .bottomLeading) {
            if showsActions {
                CopyActionButton { copyMessage() }
                    .offset(x: footnoteWidth + DesignTokens.Spacing.sm, y: MessageActions.overhang)
            }
        }
        .onHover { hovering = $0 }
        // 右键整条消息出系统菜单,里面是同一组动作;选中文字时照旧是系统的编辑菜单
        .contextMenu {
            if actions != nil {
                Button { copyMessage() } label: { Label("复制", systemImage: "doc.on.doc") }
            }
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
