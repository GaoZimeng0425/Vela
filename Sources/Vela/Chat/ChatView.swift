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
    /// 消息上复制以外的动作:填回输入框、再答一遍、朗读这条、在会话记录中查看(ADR-0059 第三批;窗口控制器接线,不给就只有复制)
    var messageActions: ChatMessageActions?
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
    /// 输入卡片上方的待办胶囊(2026-12-31 真机反馈;组装根接线,不给就不出):没做完的待办有几条、点一下开关待办面板
    var todoCapsule: TodoCapsuleOffer?
    /// 待办旁边的定时胶囊(组装根接线,不给就不出):有几条定时,点一下开关面板的「定时」那一格
    var scheduleCapsule: ScheduleCapsuleOffer?
    /// 定时旁边的记忆胶囊(组装根接线,不给就不出):点一下开关面板的「记忆」那一格
    var memoryCapsule: MemoryPanelModel?
    /// 右上角的今日用量(组装根接线,不给就不出)
    var usageToday: UsageTodayOffer?
    /// 今日用量左边的 Coding Plan 额度(组装根接线,不给就不出)
    var planQuota: PlanQuotaMonitor?

    /// 各轮的过程展开还是收起:只记用户点过的;没点过的按默认——跑完的收起,还在跑或没有最终回复的摊开
    @State var historyOverrides: [Int: Bool] = [:]
    /// 展开着的工具组(按组里第一条消息的号)、点开着的工具行(按那条消息的号)
    @State var openGroups: Set<Int> = []
    @State var openTools: Set<Int> = []
    /// 从工具卡上点出去的话(ADR-0069):点过的按钮变灰,点出来的那几轮不算「再聊一轮」
    @State var cardSayings: Set<ToolCardSaying> = []
    /// 列表往哪儿滚(发出的话贴顶、该在的位置保持住;逻辑在 ChatScrollFollow)。视图的代码只读得到「贴顶的是哪一句」:
    /// 用户滚动时每一拍都在变的那些(这一回从哪儿开始、谁刚动过列表……)不进视图状态,放 ScrollScratch
    @State var sentTurnID: Int?
    /// 列表可视范围的高:顶栏底下那段过渡的末尾到输入卡片上沿。只在窗口大小变了的时候才变——视图状态一变整个列表都要重算
    @State var listHeight: CGFloat = 0
    @State var scrollScratch = ScrollScratch()
    /// 列表从第几块排起(见 ChatHistory);nil = 还没定过
    @State var listStart: Int?
    /// 审批卡比输入卡片高出多少(没有审批就是 0):列表末尾多留这么多空,最末一条才滚得到卡的上方。
    /// 留在内容里、不算进底部的安全区:窗口最小时顶栏加上它比窗口还高,输入卡片会被挤下去,卡跟着错位
    @State var coverOverhang: CGFloat = 0
    /// 底排的下拉单(权限档、模型):开着哪一张、键盘高亮在第几行。单子本身挂在这一层(见 ComposerSelectorHookup)
    @State private var selectorMenu = SelectorMenuState()
    /// 点开着哪一条回复的本轮用量明细(ADR-0059 第二批b);明细浮层挂在这一层(见 usageDetailLayer)
    @State private var usageDetail = TurnUsageDetail()
    /// 顶栏上点开着哪一粒的明细
    @State private var headerDetail: HeaderDetail?

    var body: some View {
        ScrollViewReader { proxy in
            // 指示条与「回到最新」最先盖上去:下面的下拉单、命令弹窗、拖放提示、审批卡都在它们上面
            messageList(proxy)
                .overlayPreferenceValue(ComposerCardAnchorKey.self) { railLayer($0, proxy: proxy) }
                .overlayPreferenceValue(ComposerCardAnchorKey.self) { latestLayer($0, proxy: proxy) }
                .overlayPreferenceValue(ComposerCardAnchorKey.self) { capsuleLayer($0) }
                .overlayPreferenceValue(TurnUsageAnchorKey.self) { usageAnchor in
                    // 明细按那一粒和输入卡片两个位置摆:两把锚各在一层里读,底下垫一张透明的是为了不再把整个自己包进去
                    Color.clear.overlayPreferenceValue(ComposerCardAnchorKey.self) { inputCard in
                        usageDetailLayer(usageAnchor, inputCard: inputCard)
                    }
                }
        }
        .environment(\.attachmentGallery, gallery)
        .modifier(HeaderDetailHookup(open: $headerDetail, quota: planQuota, usage: usageToday))
        .modifier(ComposerSelectorHookup(menu: $selectorMenu, permissions: permissions, modelInfo: modelInfo, input: input))
        .modifier(ComposerMenuHookup(model: composerMenu, permissionMenuOpen: permissions.map { _ in $selectorMenu.open.isOpen(.permission) }))
        .modifier(ComposerCoverHookup(approvals: taskActions.approvals, questions: taskActions.questions, tasks: feed.tasks, voice: voice,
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

    /// 卡挂着时还没读的用户的话(最近一句),给卡的提示行(ADR-0060:卡只能按掉;审批卡与问卡共用):从消息列表倒着找
    /// 第一条还标着「待处理」的用户的话,没有就 nil。包成闭包传给 ComposerCoverHookup——
    /// 只在卡真的挂着时才算,不在 body 每次刷新都遍历消息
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
            // 占满中间剩下的宽:它按这个宽挑写法,挤不下就不出
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if let planQuota { PlanQuotaButton(monitor: planQuota, open: $headerDetail).layoutPriority(2) } // 挤的时候先让今日用量退
                if let usageToday { UsageTodayButton(offer: usageToday, open: $headerDetail).layoutPriority(1) }
            }
            pinButton
        }
        .modifier(UsageTodayRefresh(offer: usageToday, feed: feed))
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
        let liveCards = ChatTurns.liveCardTurns(in: blocks, said: Set(cardSayings.map(\.text)))
        return ScrollView {
            VStack(spacing: 0) {
                // 不用 LazyVStack:它靠估值定高,估错了列表会停在一段空白里。只排最近的一段,更早的翻上去再接(见 ChatHistory)
                VStack(alignment: .leading, spacing: 0) {
                    // 按轮排(照 ZCode):一句输入开一轮,过程收在组头下,只留最终回复露在外面
                    ForEach(blocks.dropFirst(historyStart(count: blocks.count)), id: \.id) { block in
                        switch block {
                        case .loose(let messages):
                            ForEach(messages) { message in row(message).padding(.top, Self.listSpacing) }
                        case .turn(let turn):
                            let anchor = MessageRailAnchor(model: scrollScratch.rail, turn: turn.firstID)
                            let offersSaying = liveCards.contains(turn.firstID)
                            let settled = SettledTurn(state: settledState(of: turn, offersSaying: offersSaying)) {
                                turnBody(turn, offersSaying: offersSaying)
                            }.equatable()
                            if let room = room(underSentTurn: turn, in: blocks) {
                                // 发出的那句话的这一轮:底下留出可视范围剩下的高,它才贴得到顶上。列表始终对齐到最末,
                                // 所以回复没写满一屏时这一轮的顶正好在可视范围的顶上、列表不动;写满了这一轮高出可视范围,就跟着底走。
                                // 「进行中」那一行也收进来:它和这一轮一起算有没有写满
                                VStack(alignment: .leading, spacing: 0) {
                                    settled
                                    if feed.isRunning { runningIndicator.padding(.top, Self.turnSpacing) }
                                }
                                .frame(minHeight: room, alignment: .top)
                                .background(anchor) // 指示条按它认这一轮排在哪儿
                                .padding(.top, Self.listSpacing)
                            } else {
                                settled.background(anchor).padding(.top, Self.listSpacing)
                            }
                        }
                    }
                    if feed.isRunning, !sentTurnIsLast(in: blocks) { runningIndicator.padding(.top, Self.turnSpacing) }
                }
                .frame(maxWidth: .infinity, alignment: .leading) // 一条消息都没有时也占满宽:滚动区的宽跟着内容走,不撑开会缩成一条
                .padding(.top, -Self.listSpacing) // 第一块顶上不留
                .padding(.horizontal, Self.listSideInset)
                .padding(.bottom, listBottomGap)
                .background(ScrollGlideAnchor(glide: scrollScratch.glide))
                // 列表的最末:跟底时滚到它,底部那道空才留在可视范围里。它总在
                Color.clear.frame(width: 0, height: 0).id(Self.listEndID)
            }
        }
        .scrollIndicators(.automatic)
        // 顶栏没有自己的底:消息滚到它下面时自己一路变淡、糊开。顶栏放在过渡的外面,不跟着变淡
        .modifier(BarFade())
        // 还没有消息:卡片铺满顶栏与输入卡片之间(盖在两个 safeAreaInset 里面);刚启动、上一场还没接回来时是骨架屏
        .overlay {
            if feed.messages.isEmpty, feed.loading.contains(.messages) {
                ChatSkeleton()
                    .padding(.horizontal, Self.listSideInset)
                    .padding(.bottom, Self.listBottomInset)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .clipped()
            } else if feed.messages.isEmpty {
                EmptyStateCard(icon: "bubble.left.and.bubble.right",
                               text: "在下面打字,或按住 Agent 热键说话。\n语音和文字在同一条对话里。")
                    .padding([.horizontal, .bottom], ChatStyle.composerMargin) // 左右与输入卡片对齐,底下隔开同样的空
            }
        }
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
                cardSayings = []
                resetHistory()
            } else if old.isEmpty {
                resetHistory()
            }
        }
        .onChange(of: feed.isRunning) { scrollToTarget(proxy) }
        .onAppear {
            stopGlide()
            resetHistory()
            scrollScratch.follow.reappeared()
            scrollToTarget(proxy)
        }
    }

    /// 跑着的时候这一轮末尾的那一行「进行中」。主 Agent 在等放行时也是它:要答的在审批卡上(ApprovalCover)
    private var runningIndicator: some View { TypingIndicator() }

    /// 消息列表的一行。任务卡只拿自己那张卡的数据:别的卡变了,普通消息行与其他卡不跟着重算。
    /// `ask` 是这一轮人说的那句:露在外面的行才有(「再答一遍」要把它再发一次),过程里的行不给
    @ViewBuilder
    private func row(_ message: ChatFeed.Message, ask: String? = nil) -> some View {
        if case .task(let taskID) = message.kind {
            TaskCardRow(taskID: taskID, entry: feed.tasks[taskID], actions: taskActions, offersApproval: false,
                        kinship: TaskLineageCache.shared.kinship(taskID, in: feed.tasks),
                        onExpansionChange: { key, open in toggleHistory(key, open: open) })
                .id(message.id)
        } else if message.card != nil {
            toolCard([message], offersSaying: false) // 散行里的(开头被截断的历史);轮里的在 turnBody
        } else if let text = ActivityText(tool: message.kind) {
            toolRow(message, text).id(message.id)
        } else {
            ChatRow(kind: message.kind, mark: message.mark, time: message.time, isDraft: message.id == feed.draftID,
                    interrupted: message.interrupted,
                    attachments: attachments(of: message),
                    actions: MessageActions.forRow(message, isPinned: message.id == pinnedID, ask: ask, services: messageActions),
                    turn: message.turn, messageID: message.id, usageDetail: usageDetail, opens: message.opens)
                .modifier(SentEntranceEffect(entrance: scrollScratch.glide.entrance, messageID: message.id))
                .id(message.id)
        }
    }

    /// 本轮用量的明细浮层:点开着的那一粒报上来的位置有、那一条消息还在、还带着一轮合计才画
    @ViewBuilder
    private func usageDetailLayer(_ anchor: Anchor<CGRect>?, inputCard: Anchor<CGRect>?) -> some View {
        if let anchor, let id = usageDetail.openID, let summary = feed.messages.first(where: { $0.id == id })?.turn {
            ChatDetailLayer(anchor: anchor, inputCard: inputCard, close: usageDetail.close) { _ in
                TurnUsageDetailCard(rows: TurnUsageText.detail(summary, contextWindow: feed.contextWindow))
            }
        }
    }

    /// 列表里最后一条写完的话(带时刻的那条):它的复制常显,其余悬停才出(ADR-0059 第一批)
    var pinnedID: Int? { MessageActions.pinnedID(in: feed.messages, draftID: feed.draftID) }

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

    /// 主 Agent 自己的一次工具调用:与任务卡的步骤同一套行,点开从这场对话的记录里读。走完了的行尾带耗时(ADR-0059 第二批)
    func toolRow(_ message: ChatFeed.Message, _ text: ActivityText) -> some View {
        TaskStepLine(text: text, journalID: feed.conversationID, callID: message.toolCallID, actions: taskActions,
                     durationMs: message.durationMs, open: openTools.contains(message.id)) { toggleTool(message.id) }
    }

    /// 一轮:输入、任务卡、提示行与最终回复露在外面,过程(工具调用、最终回复之前的文字)收在组头下。
    /// 还在这次运行里的轮(正在跑的,和它后面还没轮到的)过程摊开、不出组头;没有最终回复的轮(出错、被打断)也摊开
    @ViewBuilder
    private func turnBody(_ turn: ChatTurns.Turn, offersSaying: Bool) -> some View {
        let firstHistory = turn.items.firstIndex { item in if case .history = item { true } else { false } }
        VStack(alignment: .leading, spacing: Self.turnSpacing) {
            ForEach(Array(turn.items.enumerated()), id: \.element.id) { index, item in
                switch item {
                case .history(let messages):
                    // 组头只出一次,放在第一段过程前面
                    if index == firstHistory, !turn.isRunning {
                        // 时长先看账上记的(开轮到关轮,回填的历史也有);账上没有(刚跑完那一帧、旧账)再看计时器
                        HistoryHeader(label: ChatTurns.historyLabel(workedSeconds: turn.duration
                                          ?? clocks.workedSeconds(of: turn.firstID, isLive: turn.isRunning, now: .now)),
                        open: historyOpen(turn)) {
                            // 点开是用户在看历史,列表停住(见 toggleHistory)
                            if historyOpen(turn) { historyClosed(of: turn) } else { toggleHistory("turn-\(turn.firstID)", open: true) }
                            historyOverrides[turn.firstID] = !historyOpen(turn)
                        }
                    }
                    if historyOpen(turn) { historyChunk(messages, openEnd: turn.isOpenEnd(at: index)) }
                case .shown(let message):
                    row(message, ask: turnInput(turn))
                case .card(let messages):
                    toolCard(messages, offersSaying: offersSaying)
                }
            }
        }
        .stateChangeAnimation(value: historyOpen(turn))
        // 跑完之后过程自动收起,里面点开的工具组跟着看不见了:用户点的那条路自己在点的时候报,这里管自动的这条
        .onChange(of: historyOpen(turn)) { _, open in
            if !open { historyClosed(of: turn) }
        }
    }

    /// 这一轮是人说的哪句话开的头(ADR-0059 第三批「再答一遍」把它再发一次):事件开的轮、找不着的为 nil
    private func turnInput(_ turn: ChatTurns.Turn) -> String? {
        guard case .user(let text, _)? = feed.messages.first(where: { $0.id == turn.firstID })?.kind else { return nil }
        return text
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

    /// 一段过程:连着的工具调用合成一组(点开才见每一行),其余各占一行。新的一条消息拉开,工具行跟着它上面那条、近一些。`openEnd`:这一段还会接着长,末尾那组没闭合
    @ViewBuilder
    private func historyChunk(_ messages: [ChatFeed.Message], openEnd: Bool) -> some View {
        let items = ChatToolGroups.items(in: messages, openEnd: openEnd)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Group {
                    switch item {
                    case .row(let message):
                        row(message)
                    case .group(let messages, _, let closed):
                        ToolGroup(messages: messages, closed: closed, open: openGroups.contains(messages[0].id)) {
                            toggleGroup(messages[0].id)
                        } row: { message in row(message) }
                    }
                }
                .padding(.top, index == 0 ? 0 : item.isTool ? DesignTokens.Spacing.md : Self.turnSpacing)
            }
        }
    }

    /// 点开一轮的过程、一个工具组、一张任务卡是用户在看历史:列表停住,展开出来的内容才出现在组头的下面;
    /// 全收起来之后接着追(见 ChatScrollFollow.historyOpened)。`key` 是这一处的记号
    func toggleHistory(_ key: String, open: Bool) {
        if open { scrollScratch.follow.historyOpened(key) } else { scrollScratch.follow.historyClosed(key, foldingUntil: Disclosure.end) }
    }

    private func toggleGroup(_ firstID: Int) {
        toggleHistory("group-\(firstID)", open: !openGroups.contains(firstID))
        openGroups = openGroups.symmetricDifference([firstID])
    }

    func toggleTool(_ id: Int) {
        toggleHistory("tool-\(id)", open: !openTools.contains(id))
        openTools = openTools.symmetricDifference([id])
    }

    /// 图标按钮(置顶)的点击区(DESIGN.md「图标按钮」:28pt)
    static let iconButtonHit: CGFloat = 28

    /// 轮与轮之间隔开多少;一轮里面,消息与消息隔开多少。都要比一条回复里段与段的空(16)大,才看得出是两条消息
    private static let listSpacing = DesignTokens.Spacing.xxl + DesignTokens.Spacing.lg
    private static let turnSpacing = DesignTokens.Spacing.xxl
    /// 列表左右的空:正文左缘与输入卡片里的字对齐,也给左边的指示条让开
    private static let listSideInset = ChatStyle.composerMargin + ChatStyle.composerInset
    /// 滚到底时,最后一条消息与输入卡片之间留的空(DESIGN.md「卡的留白」:窗口级大卡的列表底)
    static let listBottomInset = DesignTokens.Spacing.lg
    /// 列表最末那个看不见的记号的标识;与块的标识(「turn-」「loose-」开头)不会撞
    static let listEndID = "list-end"

    // MARK: - 输入卡片

    /// 席位上有卡(审批卡或问卡)时盖在它上面:它自己隐去(玻璃是半透明的,不隐去两张卡的字会搅在一起),不销毁——
    /// 草稿、光标、录音都留着(正在录音时卡上另出一粒停止按钮,卡底亮着同一片光)
    private var inputCard: some View {
        WaitingCover(approvals: taskActions.approvals, questions: taskActions.questions) { covering in
            inputCard(isCovered: covering != nil)
        }
    }

    private func inputCard(isCovered: Bool) -> some View {
        ComposerCard(input: input, voice: voice, permissions: permissions, composerMenu: composerMenu, modelInfo: modelInfo,
                     openSelector: $selectorMenu.open, approvals: taskActions.approvals, questions: taskActions.questions,
                     turn: feed.composerTurn, isCovered: isCovered, onSend: onSend)
    }
}

/// 卡片样式常量:只剩没有令牌对应的(气泡内边距、对面留的空当、控件的高);圆角、字号从 `DesignTokens` 取,颜色从 `SurfaceColors` 取
enum ChatStyle {
    /// 输入卡片那一排控件的高:附件按钮、权限档选择器、话筒与发送的组合按钮等高(DESIGN.md「浮层」)
    static let controlHeight: CGFloat = 30
    /// 消息气泡的内边距
    static let bubbleInset: CGFloat = 12
    static let bubbleVerticalInset: CGFloat = 8
    /// 用户气泡对面留的空当:长的话也看得出是靠右的、你说的
    static let sideGap: CGFloat = 44
    /// 消息正文行与行之间多留的空,是字号的几倍:中文字面满,系统默认的行距读着挤(加上它一行约 21pt)
    static let lineSpacing: CGFloat = 0.4
    /// 输入卡片离窗口左、右、下三边的空;从它弹出的下拉单离窗口顶边也至少留这么多
    static let composerMargin = DesignTokens.Spacing.md
    /// 输入卡片的内边距,盖在它上面的审批卡同它(弹窗里的行按横向这一档与卡片里的控件左缘对齐,见 ComposerPopup)
    static let composerInset: CGFloat = 18
    static let composerTopInset: CGFloat = 14
    static let composerBottomInset: CGFloat = 12

    /// 标题是正文的几倍:一级两倍、二级一倍半,往下同 GitHub 主题。屏上主题与复制出去的富文本都从这里取,只存一份
    static func headingScale(_ level: Int) -> CGFloat {
        switch level {
        case 1: 2
        case 2: 1.5
        case 3: 1.25
        case 5: 0.875
        case 6: 0.85
        default: 1
        }
    }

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
        // 行内代码与链接的样子不在这里:带它们的段落、标题、表格格子由 ReplyInline 自己拼
        .paragraph { ReplyParagraph(block: $0) }
        .listItem { ReplyListItem(label: $0.label) }
        .heading1 { ReplyHeading(block: $0, level: 1) }
        .heading2 { ReplyHeading(block: $0, level: 2) }
        .heading3 { ReplyHeading(block: $0, level: 3) }
        .heading4 { ReplyHeading(block: $0, level: 4) }
        .heading5 { ReplyHeading(block: $0, level: 5) }
        .heading6 { ReplyHeading(block: $0, level: 6) }
        .blockquote { ReplyQuote(label: $0.label) }
        .codeBlock { ReplyCodeBlock(label: $0.label, content: $0.content) }
        .table { ReplyTable(label: $0.label) }
        .tableCell { ReplyTableCell(cell: $0) }
        .taskListMarker { ReplyTaskMarker(isCompleted: $0.isCompleted) }
        .thematicBreak { ReplyRule() }
}
