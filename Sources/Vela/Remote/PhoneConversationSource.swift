import AgentCore
import Combine
import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import Session

extension ChatFeed.InputMark {
    /// 标记的名字(消息列表与手机端同一份文案,契约的 `mark_label`)
    var labelName: String {
        switch self {
        case .pending: "待处理"
        case .unprocessed: "未处理"
        case .unsent: "待发送"
        }
    }
}

/// 手机端对话的数据源(ADR-0036 第 3.3 节):把对话窗口的消息列表(`ChatFeed`)折成 ``RemoteBridge``
/// 认的整份,变化合并到下一拍叫一次。行的分组按 Mac 窗口同一份逻辑(`ChatTurns`、`ChatToolGroups`)
/// 算好随行下发,手机不另写一份;计时读共享的 ``TurnClockMonitor``(窗口与手机两边的组头才对得上)。
///
/// 下发的行剔除草稿那行(草稿单独给,手机上同一句话不会既在行里又在草稿里);订阅列表、权限档与
/// 思考强度三处:任务卡与标题栏用量变了不算变化,不叫。
/// 活在进程全程(组装根持有),订阅不用手摘:退订令牌与观察者块都只 weak 住自己。
@MainActor
final class PhoneConversationSource: RemoteConversationSource {
    private let feed: ChatFeed
    private let clocks: TurnClockMonitor
    private let permissions: PermissionState
    /// 发话与停止,组装根接的(入口与 Esc 同一路)
    private let deliver: @MainActor (String, [InputAttachment]) -> Void
    private let stopAll: @MainActor () -> Void
    /// 手机传好的几件挪进附件库;会话目录里那份 JPEG 的位置(图名、会话编号)
    private let adopt: @MainActor ([RemoteStoredAttachment]) throws -> [InputAttachment]
    private let imageURL: @MainActor (String, String) -> URL?
    /// Vela 这次启动的随机编号(代里的 `boot_id`,适配器建一次)
    private let bootID = UUID().uuidString

    var onChange: (@MainActor () -> Void)?

    private var subscription: AnyCancellable?
    private var permissionToken: UUID?
    /// 思考强度从这里读(设置页写的那份;测试各给各的)
    private let defaults: UserDefaults
    /// 主 Agent 在 `main.json` 里写死(或对话里临时改)的强度;nil = 跟全局
    private let mainEffort: @MainActor () -> String?
    private var currentEffort: String { mainEffort() ?? ModelPreferences.reasoningEffort(in: defaults) }
    private var defaultsObserver: NSObjectProtocol?
    private var beatScheduled = false
    /// 上一拍读到的样子:四样有变才叫变化
    private var lastMessages: [ChatFeed.Message] = []
    private var lastDraftID: Int?
    private var lastRunning = false
    private var lastConversationID: String?
    /// 上一次通知出去的思考强度(设置里切了才叫)
    private var lastEffort: String

    init(feed: ChatFeed, clocks: TurnClockMonitor, permissions: PermissionState, defaults: UserDefaults,
         mainEffort: @escaping @MainActor () -> String? = { nil },
         adopt: @escaping @MainActor ([RemoteStoredAttachment]) throws -> [InputAttachment],
         imageURL: @escaping @MainActor (String, String) -> URL?,
         send: @escaping @MainActor (String, [InputAttachment]) -> Void, stop: @escaping @MainActor () -> Void) {
        self.feed = feed
        self.clocks = clocks
        self.permissions = permissions
        self.defaults = defaults
        self.mainEffort = mainEffort
        self.adopt = adopt
        self.imageURL = imageURL
        self.deliver = send
        self.stopAll = stop
        lastMessages = feed.messages
        lastDraftID = feed.draftID
        lastRunning = feed.isRunning
        lastConversationID = feed.conversationID
        lastEffort = mainEffort() ?? ModelPreferences.reasoningEffort(in: defaults)
        subscription = feed.objectWillChange.sink { [weak self] _ in self?.scheduleBeat() }
        permissionToken = permissions.onChange { [weak self] change in
            guard case .mode = change else { return }
            Task { @MainActor [weak self] in self?.onChange?() }
        }
        // 思考强度没有现成的变化通知:设置页写 UserDefaults,拿它的变化通知比一比,值变了才叫
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.effortChanged() }
            }
    }

    // MARK: - RemoteConversationSource

    /// 此刻的整份(完整可见行,分组算好;草稿那行剔除、单独给)
    func snapshot() -> RemoteConversation {
        // 读行之前先 track:组头的起跑时刻要是 track 之后的值(计时账与窗口同读一份)
        clocks.trackWithFeed()
        let isRunning = feed.isRunning
        let messages = feed.messages
        var rows: [Vela_Remote_V1_Row] = []
        var blockStarts = Set<Int64>()
        let blocks = ChatTurns.blocks(messages: messages, isRunning: isRunning)
        let liveCards = ChatTurns.liveCardTurns(in: blocks)
        for block in blocks {
            switch block {
            case .loose(let loose):
                // 散行:照原样排,不折叠(开头被截断的历史、「已重新开始」提示等)
                if let first = loose.first { blockStarts.insert(Int64(first.id)) }
                rows += loose.flatMap { message in
                    message.card == nil ? [row(message, placement: .loose)] : cardRows([message], placement: .loose, spoken: nil)
                }
            case .turn(let turn):
                blockStarts.insert(Int64(turn.firstID))
                for (index, item) in turn.items.enumerated() {
                    switch item {
                    case .shown(let message):
                        rows.append(row(message, placement: .shown, turnID: Int64(turn.firstID)))
                    case .card(let messages):
                        rows += cardRows(messages, placement: .shown, turnID: Int64(turn.firstID), spoken: liveCards[turn.firstID])
                    case .history(let segment):
                        // 一段过程:连着的工具行(≥2 行)合成一组,组里每行带 ToolGroup
                        let segmentID = Int64(segment.first?.id ?? 0)
                        for grouped in ChatToolGroups.items(in: segment, openEnd: turn.isOpenEnd(at: index)) {
                            switch grouped {
                            case .row(let message):
                                rows.append(row(message, placement: .process, turnID: Int64(turn.firstID), segmentID: segmentID))
                            case .group(let groupMessages, let categories, let closed):
                                let group = Vela_Remote_V1_ToolGroup.with {
                                    $0.groupID = Int64(groupMessages[0].id)
                                    $0.summary = ChatToolGroups.header(of: groupMessages, categories: categories, closed: closed)
                                    $0.icon = Self.proto(ChatToolCategory.leadingCategory(for: categories))
                                    $0.open = !closed
                                }
                                rows += groupMessages.map {
                                    row($0, placement: .process, turnID: Int64(turn.firstID), segmentID: segmentID, toolGroup: group)
                                }
                            }
                        }
                    }
                }
                // 轮首行带组头(没有过程行的轮照样带,手机决定出不出):label 跑完的才有,时长先看账上记的、再看共享的计时器
                if let index = rows.lastIndex(where: { $0.id == Int64(turn.firstID) }) {
                    rows[index].grouping.turn = Vela_Remote_V1_TurnHeader.with {
                        $0.running = turn.isRunning
                        $0.hasFinalReply_p = turn.hasFinalReply
                        $0.label = turn.isRunning ? "" : ChatTurns.historyLabel(workedSeconds: turn.duration
                            ?? clocks.workedSeconds(of: turn.firstID, isLive: turn.isRunning, now: .now))
                        $0.startedAtMs = clocks.startedAtMs(of: turn.firstID)
                    }
                }
            }
        }
        // 草稿那行不进行里:编号、正文单列(草稿总在末尾,剔掉它不动别的行的分组)
        if let draftID = feed.draftID {
            rows.removeAll { $0.id == Int64(draftID) }
        }
        return RemoteConversation(
            rows: rows, blockStarts: blockStarts, draft: draft, running: isRunning,
            generation: generation, permissionMode: PhoneOptionMapping.proto(permissions.mode),
            permissionOptions: PermissionMode.allCases.map { mode in
                .with { $0.mode = PhoneOptionMapping.proto(mode); $0.label = mode.title; $0.detail = mode.detail }
            },
            effort: PhoneOptionMapping.proto(currentEffort),
            effortOptions: ModelPreferences.effortLevels.map { level in
                .with { $0.effort = PhoneOptionMapping.proto(level); $0.label = ComposerCommands.effortLabel(level) }
            })
    }

    func send(text: String, attachments: [RemoteStoredAttachment]) throws {
        do {
            deliver(text, try adopt(attachments))
        } catch {
            DebugLog.write("手机传来的附件没挪进附件库:\(error)")
            throw error
        }
    }

    func stop() {
        stopAll()
    }

    // MARK: - 变化

    /// 列表变了一拍:合并到下一拍再读(同一拍几次改动只算一次)
    private func scheduleBeat() {
        guard !beatScheduled else { return }
        beatScheduled = true
        Task { @MainActor [weak self] in
            self?.beatScheduled = false
            self?.beat()
        }
    }

    /// 计时先 track 再读;消息列表、草稿、运行状态、当前对话四样有变才叫(任务卡、用量变了不算)
    private func beat() {
        clocks.trackWithFeed()
        let messages = feed.messages
        let draftID = feed.draftID
        let running = feed.isRunning
        let conversationID = feed.conversationID
        guard messages != lastMessages || draftID != lastDraftID
            || running != lastRunning || conversationID != lastConversationID else { return }
        lastMessages = messages
        lastDraftID = draftID
        lastRunning = running
        lastConversationID = conversationID
        onChange?()
    }

    /// 设置里切了思考强度:值变了才叫
    private func effortChanged() {
        let effort = currentEffort
        guard effort != lastEffort else { return }
        lastEffort = effort
        onChange?()
    }

    // MARK: - 折行

    /// 正在流式写的草稿(nil = 没有):编号是那行的负数行号,正文是助手文字
    private var draft: Vela_Remote_V1_Draft? {
        guard let draftID = feed.draftID,
              let row = feed.messages.first(where: { $0.id == draftID }),
              case .assistant(let text) = row.kind else { return nil }
        return .with { $0.id = Int64(draftID); $0.text = text }
    }

    /// 代:对话编号取列表跟着的会话(nil = 还没接上,发空),启动编号是适配器建的那份
    private var generation: Vela_Remote_V1_Generation {
        .with {
            $0.conversationID = feed.conversationID ?? ""
            $0.bootID = bootID
        }
    }

    /// 一行:种类、标记与分组照折
    private func row(_ message: ChatFeed.Message, placement: Vela_Remote_V1_RowPlacement,
                     turnID: Int64 = 0, segmentID: Int64 = 0,
                     toolGroup: Vela_Remote_V1_ToolGroup? = nil) -> Vela_Remote_V1_Row {
        .with {
            $0.id = Int64(message.id)
            $0.grouping.placement = placement
            $0.grouping.turnID = turnID
            $0.grouping.segmentID = segmentID
            $0.timeMs = message.time.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) } ?? 0
            if let toolGroup { $0.grouping.toolGroup = toolGroup }
            switch message.kind {
            case .user(let text, let source):
                // 旧手机不认附件:`text` 末尾照旧补一行名字;新手机读 `plain_text` 与 `attachments`
                let names = message.attachments.map(\.file.name).joined(separator: "、")
                $0.user.text = [text, names.isEmpty ? "" : "附件:" + names].filter { !$0.isEmpty }.joined(separator: "\n")
                if !message.attachments.isEmpty {
                    $0.user.plainText = text
                    $0.user.attachments = message.attachments.map(proto)
                }
                $0.user.source = Self.proto(source)
                $0.user.sourceLabel = source.labelName
            case .assistant(let text):
                $0.assistant.markdown = text
                // 跑完的那一轮、最后那条回复带这一轮的用量(ADR-0059 第五批),手机写在时间后面
                if let turn = message.turn, let usage = Self.proto(turn) { $0.assistant.usage = usage }
            case .tool(let callID, let name, let summary, let status):
                $0.tool.callID = callID
                $0.tool.name = name
                $0.tool.summary = summary
                $0.tool.action = ToolActivity.action(of: name)
                switch status {
                case .running:
                    $0.tool.status = .running // RUNNING 的 result 为空
                case .ok(let detail):
                    $0.tool.status = .ok
                    $0.tool.result = detail
                case .failed(let detail):
                    $0.tool.status = .failed
                    $0.tool.result = detail
                }
            case .notice(let text):
                $0.notice.text = text
            case .eventLabel(let title, let source):
                $0.eventLabel.title = title
                $0.eventLabel.source = Self.proto(source)
                $0.eventLabel.sourceLabel = source.labelName
            case .task(let taskID):
                $0.task.taskID = taskID
            }
            if let mark = message.mark {
                switch mark {
                case .pending: $0.mark = .pending
                case .unprocessed: $0.mark = .unprocessed
                case .unsent: $0.mark = .unsent
                }
                $0.markLabel = mark.labelName
            }
        }
    }

    /// 画成一张卡的几次调用(ADR-0070 第 14 条):卡挂在第一行上,其余的行写明合进了哪一行
    private func cardRows(_ messages: [ChatFeed.Message], placement: Vela_Remote_V1_RowPlacement, turnID: Int64 = 0,
                          spoken: Set<String>?) -> [Vela_Remote_V1_Row] {
        var rows = messages.map { row($0, placement: placement, turnID: turnID) }
        guard let first = rows.first, let card = ToolCard.merged(messages.compactMap(\.card)) else { return rows }
        rows[0].tool.card = Self.proto(card, spoken: spoken)
        for index in rows.indices.dropFirst() { rows[index].tool.drawnIn = first.id }
        return rows
    }

    /// 卡底的「在日历中打开」不发:打开的是 Mac 的日历(第 15 条)。`spoken` 见 `ChatTurns.liveCardTurns`
    static func proto(_ card: ToolCard, spoken: Set<String>?) -> Vela_Remote_V1_ToolCard {
        .with {
            $0.title = card.title
            $0.dropped = Int32(card.dropped)
            $0.rows = card.rows.map { row in
                .with {
                    $0.lead = row.lead ?? ""
                    $0.text = row.text
                    $0.note = row.note ?? ""
                    guard let spoken, let button = row.button, case .say(let text) = button.action else { return }
                    $0.button = .with {
                        $0.title = button.title
                        $0.say = text
                        $0.used = spoken.contains(text)
                    }
                }
            }
        }
    }

    /// 一个附件:名字、种类、取缩略图的编号(没存下画面的没有)。Mac 上的路径不下发
    private func proto(_ attachment: ChatAttachment) -> Vela_Remote_V1_Attachment {
        .with {
            $0.name = attachment.file.name
            $0.kind = switch attachment.file.kind {
            case .image: .image
            case .file: .file
            case .folder: .folder
            }
            if let image = attachment.image, let session = feed.conversationID {
                $0.thumbnailID = PhoneAttachmentSource.thumbnailID(session: session, image: image)
            }
        }
    }

    /// 缩略图编号 → 图的位置。只在此刻列表里的行上找:编号是算出来的,找不到的一概没有
    func picture(_ thumbnailID: String) -> URL? {
        guard let session = feed.conversationID else { return nil }
        return feed.messages.lazy.flatMap(\.attachments).compactMap(\.image)
            .first { PhoneAttachmentSource.thumbnailID(session: session, image: $0) == thumbnailID }
            .flatMap { imageURL($0, session) }
    }

    // MARK: - 契约的枚举

    private static func proto(_ source: ChatFeed.Source) -> Vela_Remote_V1_Source {
        switch source {
        case .voice: .voice
        case .text: .text
        case .phone: .phone
        case .webhook: .webhook
        case .schedule: .schedule
        case .task: .task
        case .plugin: .plugin
        }
    }

    private static func proto(_ category: ChatToolCategory) -> Vela_Remote_V1_ToolCategory {
        switch category {
        case .lookUp: .lookUp
        case .task: .task
        case .run: .other // 契约里没有「执行」这一类;主 Agent 也没有这类工具
        case .note: .note
        case .other: .other
        }
    }

    /// 一轮的用量:这一轮没报用量就是没有;输入输出照数,缓存与思考、用时、模型、强度有才写
    private static func proto(_ turn: TurnSummary) -> Vela_Remote_V1_TurnUsage? {
        guard let usage = turn.usage else { return nil }
        return .with {
            $0.input = Int64(usage.input)
            $0.output = Int64(usage.output)
            if let cached = usage.cachedInput { $0.cachedInput = Int64(cached) }
            if let reasoning = usage.reasoningOutput { $0.reasoningOutput = Int64(reasoning) }
            $0.calls = Int32(turn.calls)
            $0.retries = Int32(turn.retries)
            if let duration = turn.durationMs { $0.durationMs = duration }
            $0.model = turn.model ?? ""
            $0.effort = turn.effort ?? ""
        }
    }

    // 权限档与思考强度的换算在 PhoneOptionMapping(与手机的命令写回共用一份)

    // MARK: - 组装根的装配

    /// 接线(ADR-0036 第 3.1、7 节):数据源适配 + 对话服务 + 附件服务,`extraServices` 每次起服务端时算一遍、
    /// 返回同一个服务实例——每个监听地址各起一个服务端,注册的是同一份(去重表、流注册表全机一份)。
    /// 单独成函数,接线测试从这里核对(AppEnvironment 在单测里建不起来,测试直接调它)
    @MainActor
    static func wired(feed: ChatFeed, clocks: TurnClockMonitor, permissions: PermissionState, defaults: UserDefaults = .standard,
                      mainEffort: @escaping @MainActor () -> String? = { nil },
                      incoming: AttachmentStore = .phoneIncoming, store: AttachmentStore = .standard,
                      imageURL: @escaping @MainActor (String, String) -> URL? = { _, _ in nil },
                      send: @escaping @MainActor (String, [InputAttachment]) -> Void,
                      stop: @escaping @MainActor () -> Void
    ) -> (source: PhoneConversationSource, service: RemoteConversationService,
          services: @Sendable () -> [any RegistrableRPCService]) {
        let source = PhoneConversationSource(
            feed: feed, clocks: clocks, permissions: permissions, defaults: defaults, mainEffort: mainEffort,
            adopt: { try store.adopt($0, from: incoming) }, imageURL: imageURL, send: send, stop: stop)
        let attachments = RemoteAttachmentService(
            source: PhoneAttachmentSource(incoming: incoming, picture: { [weak source] in source?.picture($0) }))
        let service = RemoteConversationService(source: source, attachments: attachments)
        return (source, service, { [service, attachments] in [service, attachments] })
    }
}
