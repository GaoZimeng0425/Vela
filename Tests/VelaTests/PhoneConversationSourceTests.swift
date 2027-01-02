import AgentCore
import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import SessionCore
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 手机端对话的数据源(ADR-0036 第 3.3 节):对着真的 `ChatFeed` 折行、分组、代与变化通知;
/// 装配(`PhoneConversationSource.wired`)返回的服务清单。投影事件用会话日志直接摆(写法同 ChatScript)
@MainActor
@Suite("PhoneConversationSource", .timeLimit(.minutes(5)))
struct PhoneConversationSourceTests {
    /// 发话与停止的记号(闭包在 Rig 初始化里创建,捕获它而不是未初始化完的 self)
    @MainActor
    private final class Recorder {
        var texts: [String] = []
        var files: [[InputAttachment]] = []
        var stops = 0
        var changes = 0
    }

    /// 一场跟着的会话、列表、共享计时、权限档与数据源(测试里发话与停止记在本对象上)
    @MainActor
    final class Rig {
        let store = SessionStore()
        let registry: SessionProjectionRegistry
        let chat: SessionProjectionHandle<ChatProjection>
        let inboxHandle: SessionProjectionHandle<InboxProjection>
        let inbox: SessionCore.AgentInbox
        let session: SessionLog
        let feed = ChatFeed()
        let clocks: TurnClockMonitor
        let permissions = PermissionState()
        /// 自己的一份偏好:测试并行跑,共用系统那份会读到别的测试临时写的值,还会留到下次
        let defaults: UserDefaults
        private let recorder = Recorder()
        /// 手机发的话与 Stop 调过的次数
        var sent: [String] { recorder.texts }
        var sentFiles: [[InputAttachment]] { recorder.files }
        var stopped: Int { recorder.stops }
        /// onChange 叫过的次数
        var changes: Int { recorder.changes }
        let source: PhoneConversationSource
        /// 装配出来的服务清单(附件要自己给两处目录,不给的用例不传附件)
        let services: [any RegistrableRPCService]

        init(clock: TestClock? = nil, sandbox: AttachmentSandbox? = nil) throws {
            defaults = try #require(UserDefaults(suiteName: TestTempRoot.suiteName("phone")))
            registry = SessionProjectionRegistry(store: store)
            chat = try registry.register(ChatProjection())
            inboxHandle = try registry.register(InboxProjection())
            session = try store.create("phone-\(UUID().uuidString.prefix(8))")
            inbox = SessionCore.AgentInbox(session: session, handle: inboxHandle)
            try feed.follow(session, chat: chat, inbox: inboxHandle, registry: registry)
            clocks = clock.map { clock in TurnClockMonitor(now: { clock.read }) } ?? TurnClockMonitor()
            clocks.observe(feed)
            let recorder = self.recorder
            let nowhere = AttachmentStore(root: TestTempRoot.url.appendingPathComponent("不该写到这里"), temporaryRoots: [])
            let wired = PhoneConversationSource.wired(
                feed: feed, clocks: clocks, permissions: permissions, defaults: defaults,
                incoming: sandbox?.incoming ?? nowhere, store: sandbox?.store ?? nowhere,
                imageURL: { name, _ in sandbox?.files.appendingPathComponent(name) },
                send: {
                    recorder.texts.append($0)
                    recorder.files.append($1)
                },
                stop: { recorder.stops += 1 })
            source = wired.source
            services = wired.services()
            source.onChange = { recorder.changes += 1 }
        }

        /// 换跟着另一场对话(重新开始、切回进同一口):投影的句柄按场取状态,复用
        func followAnother() throws {
            let other = try store.create("phone-other-\(UUID().uuidString.prefix(8))")
            try feed.follow(other, chat: chat, inbox: inboxHandle, registry: registry)
        }

        func splice(id: String, text: String, target: InboxTarget = .nextTurn, attachments: [ContentBlock] = []) throws {
            try inbox.append(target, UserMessage(id: id, content: [.text(TextBlock(text: text))] + attachments, source: .user))
        }

        /// 读走之后循环入账的那句
        func record(id: String, text: String) throws {
            try session.append(.userMessage(UserMessage(id: id, content: [.text(TextBlock(text: text))], source: .user)),
                               surfaceOp: .append)
        }

        func reply(_ text: String, calls: [AgentCore.ToolCall] = [], step: Int = 1, turn: Int = 1) throws {
            try session.append(.assistantMessage(AssistantMessageData(
                turn: turn, step: step,
                message: SessionCore.AssistantMessage(
                    id: UUID().uuidString, content: SessionRequestAssembly.content(of: AgentCore.AssistantMessage(text: text, calls: calls)),
                    source: ModelMessageSource(provider: "p", model: "m")),
                stream: [], usage: nil)),
            surfaceOp: .append)
        }

        func result(callID: String, _ detail: String, ok: Bool = true, step: Int = 1, turn: Int = 1) throws {
            let message = ToolResultMessage(
                id: UUID().uuidString, content: [.text(TextBlock(text: detail))],
                source: ToolMessageSource(callId: callID), toolCallId: callID, isError: ok ? nil : true)
            try session.append(.toolResult(ToolResultData(turn: turn, step: step, message: message)), surfaceOp: .append)
        }

        /// 手机上的一句进列表的话(入账写法:〔手机 · …〕)
        static func phoneSaid(_ id: String, _ said: String) -> String {
            EventInputLabel.render(source: .phone, title: id, body: "用户说:「\(said)」")
        }

        func waitChanges(atLeast count: Int) async {
            #expect(await TestWaits.untilOnMain { self.changes >= count })
        }
    }

    /// 对话窗口控制器用的语音输入假件(同 ChatWindowPinTests 的做法)
    private func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    // MARK: - 行与代

    @Test("还没接上对话:列表的 conversationID 与代的 conversation_id 都是空;接上后是会话 id")
    func generationFollowsConversation() throws {
        let feed = ChatFeed()
        let clocks = TurnClockMonitor()
        let source = PhoneConversationSource.wired(
            feed: feed, clocks: clocks, permissions: PermissionState(),
            send: { _, _ in }, stop: {}).source
        #expect(feed.conversationID == nil)
        #expect(source.snapshot().generation.conversationID == "") // 还没接上
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let chat = try registry.register(ChatProjection())
        let inbox = try registry.register(InboxProjection())
        let session = try store.create("phone-gen")
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)
        #expect(feed.conversationID == session.id)
        let snapshot = source.snapshot()
        #expect(snapshot.generation.conversationID == session.id)
        // 同一次启动的 boot_id 不变
        let again = source.snapshot()
        #expect(snapshot.generation.bootID == again.generation.bootID)
        #expect(!again.generation.bootID.isEmpty)
    }

    @Test("手机发话出行:用户行带手机来源与来源名,轮首行带组头字段;提示行照原样")
    func phoneInputBecomesUserRow() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "看一眼日志"))
        #expect(await TestWaits.untilOnMain { rig.feed.messages.contains { $0.kind == .user("看一眼日志", .phone) } })
        await rig.waitChanges(atLeast: 1)

        let snapshot = rig.source.snapshot()
        #expect(snapshot.rows.count == 1)
        let row = snapshot.rows[0]
        #expect(row.id == Int64(rig.feed.messages[0].id))
        #expect(row.user.text == "看一眼日志" && row.user.source == .phone && row.user.sourceLabel == "手机")
        #expect(row.grouping.placement == .shown && row.grouping.turnID == row.id)
        // 轮首行带组头:跑完、没有计时账 → label「已处理」、起跑时刻量不到
        #expect(row.grouping.hasTurn && row.grouping.turn.running == false && row.grouping.turn.hasFinalReply_p == false)
        #expect(row.grouping.turn.label == "已处理" && row.grouping.turn.startedAtMs == 0)
        #expect(!snapshot.running)
    }

    @Test("插队的话标「待处理」;提示行照原样发")
    func marksAndNotices() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "第一句"))
        rig.feed.turnBegan()
        try rig.splice(id: "e2", text: Rig.phoneSaid("e2", "插一句"), target: .nextStep)
        #expect(await TestWaits.untilOnMain {
            rig.feed.messages.count == 2 && rig.feed.messages.last?.mark == .pending
        })
        rig.feed.addNotice("出错:试了三次")
        #expect(await TestWaits.untilOnMain { rig.feed.messages.count == 3 })

        let snapshot = rig.source.snapshot()
        let pending = try #require(snapshot.rows.last { $0.user.text == "插一句" })
        #expect(pending.mark == .pending && pending.markLabel == "待处理")
        let notice = try #require(snapshot.rows.last { if case .notice = $0.kind { return true } else { return false } })
        #expect(notice.notice.text == "出错:试了三次" && notice.grouping.placement == .shown)
    }

    @Test("草稿:行里不含草稿那行,草稿单列(编号是负数行号、正文是助手文字);落定时行来草稿清")
    func draftSeparateFromRows() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "问一句"))
        rig.feed.turnBegan()
        try rig.inbox.claim(.nextTurn, turn: 1)
        try rig.record(id: "e1", text: Rig.phoneSaid("e1", "问一句"))
        rig.feed.handle(TextDelta("你"))
        rig.feed.handle(TextDelta("好"))
        #expect(await TestWaits.untilOnMain { rig.feed.draftID != nil })

        var snapshot = rig.source.snapshot()
        let draftID = try #require(rig.feed.draftID)
        #expect(snapshot.rows.contains { $0.id == Int64(draftID) } == false) // 行里不含草稿
        let draft = try #require(snapshot.draft)
        #expect(draft.id == Int64(draftID) && draft.text == "你好")

        // 落定:最终回复以行到来,草稿清掉(同一份快照里两样都对)
        try rig.reply("你好呀")
        #expect(await TestWaits.untilOnMain { rig.feed.draftID == nil && rig.feed.messages.contains { $0.kind == .assistant("你好呀") } })
        snapshot = rig.source.snapshot()
        #expect(snapshot.draft == nil)
        #expect(snapshot.rows.contains { $0.assistant.markdown == "你好呀" })
    }

    @Test("带附件的话:附件单列(名字、种类),正文原样另给;旧手机读的 text 后面照旧补一行名字")
    func attachmentsListed() throws {
        let rig = try Rig()
        let files = [InputAttachment(path: "/a.png", name: "a.png", kind: .image),
                     InputAttachment(path: "/b.pdf", name: "b.pdf", kind: .file)]
        rig.feed.addUnsentInput(id: "1", text: "看", source: .phone, attachments: files)
        rig.feed.addUnsentInput(id: "2", text: "", source: .phone, attachments: [files[0]])
        rig.feed.addUnsentInput(id: "3", text: "没带", source: .phone, attachments: [])
        let said = rig.source.snapshot().rows.map(\.user)
        #expect(said.map(\.text) == ["看\n附件:a.png、b.pdf", "附件:a.png", "没带"])
        #expect(said.map(\.plainText) == ["看", "", ""]) // 没带附件的不另发一份原话
        #expect(said[0].attachments.map(\.name) == ["a.png", "b.pdf"] && said[0].attachments.map(\.kind) == [.image, .file])
        #expect(said[0].attachments.map(\.thumbnailID) == ["", ""]) // 画面还没存进会话目录
        let sent = try rig.source.snapshot().rows.map { try $0.jsonString() }.joined()
        #expect(!sent.contains("/a.png") && !sent.contains("/b.pdf")) // 路径不下发
    }

    @Test("工具卡下发:最近一轮才带按钮,说过的那句标成用过;再聊过别的之后没有按钮")
    func toolCardButtons() throws {
        let card = try #require(ToolCard(title: "待办 · 2 条", rows: [
            .init(text: "买牛奶", note: "今天", button: .init(title: "勾掉", action: .say(text: "勾掉 1"))),
            .init(text: "交房租", button: .init(title: "勾掉", action: .say(text: "勾掉 2"))),
        ], footer: .init(title: "在日历中打开", action: .openCalendar)))
        let live = PhoneConversationSource.proto(card, spoken: ["勾掉 1"])
        #expect(live.title == "待办 · 2 条" && live.rows.map(\.text) == ["买牛奶", "交房租"] && live.rows[0].note == "今天")
        #expect(live.rows.map(\.button.say) == ["勾掉 1", "勾掉 2"] && live.rows.map(\.button.used) == [true, false])
        #expect(PhoneConversationSource.proto(card, spoken: nil).rows.allSatisfy { !$0.hasButton })
    }

    @Test("时刻与 Mac 气泡下面那个同源;提示行没有时刻,是 0")
    func messageTime() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "几点了"))
        #expect(await TestWaits.untilOnMain { rig.feed.messages.count == 1 })
        rig.feed.addNotice("一条提示")
        #expect(await TestWaits.untilOnMain { rig.feed.messages.count == 2 })
        let shown = try #require(rig.feed.messages.first?.time)
        let times = rig.source.snapshot().rows.map(\.timeMs)
        #expect(times == [Int64((shown.timeIntervalSince1970 * 1_000).rounded()), 0] && times[0] > 1_700_000_000_000)
    }

    @Test("跑完的一轮,最后那条回复带这一轮的用量:输入输出照数,缓存与思考有才带,另有次数、模型与强度;没报用量的回复不带(ADR-0059 第五批)")
    func turnUsageOnLastReply() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "几点了")) // 先有一句排队的话,再开轮
        try rig.session.append(.turnStart(TurnStartData(turn: 1))) // 开轮、关轮不进对话面,不带 surfaceOp
        try rig.session.append(.assistantMessage(AssistantMessageData(
            turn: 1, step: 1,
            message: SessionCore.AssistantMessage(id: "r1", content: [.text(TextBlock(text: "好的"))],
                                                  source: ModelMessageSource(provider: "p", model: "glm")),
            stream: [], usage: SessionRequestAssembly.usage(AgentCore.TokenUsage(input: 86_000, output: 3_200, cachedInput: 72_000)))),
        surfaceOp: .append)
        try rig.session.append(.turnEnd(TurnEndData(turn: 1, reason: .completed)))
        // 等到关轮也入账(合计挂在关轮那一刻)
        #expect(await TestWaits.untilOnMain { rig.feed.messages.last?.kind == .assistant("好的") && rig.feed.messages.last?.turn != nil })
        let usage = try #require(rig.source.snapshot().rows.last).assistant
        #expect(usage.hasUsage)
        #expect(usage.usage.input == 86_000 && usage.usage.output == 3_200 && usage.usage.cachedInput == 72_000)
        #expect(!usage.usage.hasReasoningOutput && usage.usage.calls == 1 && usage.usage.retries == 0)
        #expect(usage.usage.model == "glm" && usage.usage.effort.isEmpty)
        // 夹具的回复不带用量、也没开轮(另起一场):这一行就没有用量
        let bare = try Rig()
        try bare.reply("没有用量的")
        #expect(await TestWaits.untilOnMain { bare.feed.messages.contains { $0.kind == .assistant("没有用量的") } })
        #expect(try #require(bare.source.snapshot().rows.last).assistant.hasUsage == false)
    }

    @Test("缩略图编号:只认此刻列表里的行带的;换一场对话就不认了,编号里看不出文件名")
    func thumbnailIDs() async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let rig = try Rig(sandbox: sandbox)
        let photo = InputAttachment(path: "/x/照片.png", name: "照片.png", kind: .image)
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "看"), attachments: [photo.block(image: "e1-1.jpg")])
        #expect(await TestWaits.untilOnMain { rig.feed.messages.first?.attachments.count == 1 })
        let id = try #require(rig.source.snapshot().rows.first?.user.attachments.first?.thumbnailID)
        #expect(id.count == 32 && id.allSatisfy(\.isHexDigit)) // 只有散列,没有文件名
        #expect(rig.source.picture(id) == sandbox.files.appendingPathComponent("e1-1.jpg"))
        for other in ["", "e1-1.jpg", "../e1-1.jpg", String(id.reversed())] { #expect(rig.source.picture(other) == nil, "\(other)") }
        try rig.followAnother()
        #expect(rig.source.picture(id) == nil)
    }

    @Test("「待发送」行:来源手机、标记待发送;发出后被删")
    func unsentRowComesAndGoes() async throws {
        let rig = try Rig()
        rig.feed.addUnsentInput(id: "e9", text: "攒着的话", source: .phone)
        let snapshot = rig.source.snapshot()
        let row = try #require(snapshot.rows.first { $0.user.text == "攒着的话" })
        #expect(row.user.source == .phone && row.user.sourceLabel == "手机")
        #expect(row.mark == .unsent && row.markLabel == "待发送")

        rig.feed.removeUnsentInput(id: "e9")
        #expect(await TestWaits.untilOnMain { !rig.feed.messages.contains { $0.mark == .unsent } })
        #expect(rig.source.snapshot().rows.contains { $0.user.text == "攒着的话" } == false)
    }

    @Test("按轮分组:过程行收进段号,连着的同类工具合成组(组头文字与图标类别);最终回复露在外面")
    func groupingAndToolGroups() async throws {
        let rig = try Rig(clock: TestClock(Date(timeIntervalSince1970: 1_000)))
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "查一下"))
        #expect(await TestWaits.untilOnMain { rig.feed.messages.contains { $0.kind == .user("查一下", .phone) } }) // 真实运行里行先落,才开跑
        rig.feed.turnBegan()
        #expect(await TestWaits.untilOnMain { rig.source.snapshot().running }) // 真实运行里起跑与收尾隔着一拍
        try rig.inbox.claim(.nextTurn, turn: 1)
        try rig.record(id: "e1", text: Rig.phoneSaid("e1", "查一下"))
        let tool = AgentCore.ToolCall(id: "c1", name: MainAgentTools.searchToolName, args: ["query": "日志"])
        let tool2 = AgentCore.ToolCall(id: "c2", name: MainAgentTools.searchToolName, args: ["query": "再看"])
        try rig.reply("", calls: [tool])
        try rig.result(callID: "c1", "找到了")
        try rig.reply("", calls: [tool2], step: 2)
        try rig.result(callID: "c2", "又找到了", step: 2)
        try rig.reply("都在这里", step: 3)
        rig.feed.endTurn(.done, reason: nil)
        #expect(await TestWaits.untilOnMain { rig.feed.messages.contains { $0.kind == .assistant("都在这里") } && !rig.feed.isRunning })

        let snapshot = rig.source.snapshot()
        let userRowID = Int64(rig.feed.messages[0].id)
        let toolRows = snapshot.rows.filter { row in
            if case .tool = row.kind { return true } else { return false }
        }
        #expect(toolRows.count == 2)
        for tool in toolRows {
            #expect(tool.grouping.placement == .process && tool.grouping.turnID == userRowID)
            #expect(tool.grouping.segmentID == toolRows[0].id) // 相邻过程行连成一段
            #expect(tool.grouping.hasToolGroup)
            #expect(tool.grouping.toolGroup.groupID == toolRows[0].id)
            #expect(tool.grouping.toolGroup.summary == "已查阅 2 项")
            #expect(tool.grouping.toolGroup.icon == .lookUp && !tool.grouping.toolGroup.open)
            #expect(tool.tool.action == "翻记录" && tool.tool.name == MainAgentTools.searchToolName)
        }
        #expect(toolRows.map(\.tool.summary) == ["日志", "再看"])
        let replyRow = try #require(snapshot.rows.last { if case .assistant = $0.kind { return true } else { return false } })
        #expect(replyRow.grouping.placement == .shown && replyRow.grouping.turnID == userRowID)
        // 组头:量到了时长写「已工作 …」;注入的钟起跑与结账同一时刻 → 1 秒
        let header = try #require(snapshot.rows.first { $0.user.text == "查一下" }).grouping.turn
        #expect(header.hasFinalReply_p && header.label == "已工作 1 秒" && header.startedAtMs == 0)
    }

    @Test("还没闭合的工具组:组头是最近一步的说明、带 open;认不出类别的(MCP)也进组")
    func openToolGroup() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "记一笔"))
        #expect(await TestWaits.untilOnMain { !rig.feed.messages.isEmpty })
        try rig.record(id: "e1", text: Rig.phoneSaid("e1", "记一笔"))
        rig.feed.turnBegan()
        try rig.reply("", calls: [AgentCore.ToolCall(id: "c1", name: MainAgentTools.searchToolName, args: ["query": "日志"])])
        try rig.result(callID: "c1", "找到了")
        try rig.reply("", calls: [AgentCore.ToolCall(id: "c2", name: "mcp__pulse__create_note", args: ["title": "周报"])], step: 2)
        func groups() -> [Vela_Remote_V1_ToolGroup] {
            rig.source.snapshot().rows.filter(\.grouping.hasToolGroup).map(\.grouping.toolGroup)
        }
        #expect(await TestWaits.untilOnMain { groups().count == 2 })
        #expect(groups().allSatisfy { $0.open && $0.summary == "调用工具 周报" && $0.icon == .lookUp })
    }

    @Test("正在跑的轮:组头 running、label 为空、起跑时刻交得出(共享计时同一份)")
    func runningTurnHeader() async throws {
        let rig = try Rig(clock: TestClock(Date(timeIntervalSince1970: 1_000)))
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "做点事"))
        #expect(await TestWaits.untilOnMain { rig.feed.messages.contains { $0.kind == .user("做点事", .phone) } })
        rig.feed.turnBegan()
        #expect(await TestWaits.untilOnMain { rig.source.snapshot().running && rig.source.snapshot().rows.count == 1 })
        let snapshot = rig.source.snapshot()
        let header = try #require(snapshot.rows.first { $0.grouping.hasTurn }).grouping.turn
        #expect(header.running && header.label.isEmpty)
        #expect(header.startedAtMs == 1_000_000) // 与 TurnClockMonitorTests 同读一份账
    }

    @Test("follow 换了对话:代的 conversation_id 变了")
    func followSwitchChangesGeneration() throws {
        let rig = try Rig()
        let before = rig.source.snapshot().generation.conversationID
        try rig.followAnother()
        #expect(rig.source.snapshot().generation.conversationID != before)
        #expect(rig.source.snapshot().generation.conversationID != "")
    }

    // MARK: - 变化通知

    @Test("列表变了叫一次;任务卡变了不算变化(整份一个字不动)")
    func onChangeOnFeedChanges() async throws {
        let rig = try Rig()
        try rig.splice(id: "e1", text: Rig.phoneSaid("e1", "问一句"))
        await rig.waitChanges(atLeast: 1)
        let unchanged = rig.source.snapshot()
        // 任务卡数据转交(看板到列表):行、草稿、运行状态、代都没动 → 不叫、整份不变
        rig.feed.updateTask(.init(taskID: "t-1", kind: "desktop", instruction: "新建备忘录", stage: .running, worker: "desktop"))
        #expect(rig.source.snapshot() == unchanged)
    }

    @Test("权限档变了叫一次:快照带当前档与全部选项(Mac 的次序与文案)")
    func permissionModeChange() async throws {
        let rig = try Rig()
        let standard = rig.source.snapshot()
        #expect(standard.permissionMode == .standard)
        #expect(standard.permissionOptions.map(\.label) == ["只读规划", "标准", "自动放行"])
        #expect(standard.permissionOptions.first { $0.mode == .readOnly }?.detail == PermissionMode.readOnly.detail)

        rig.permissions.setMode(.autoApprove)
        await rig.waitChanges(atLeast: 1)
        #expect(rig.source.snapshot().permissionMode == .autoApprove)
    }

    @Test("思考强度变了叫一次:设置页写 UserDefaults,值变了快照跟着变(选项表带 Mac 的名字)")
    func effortChange() async throws {
        let rig = try Rig()
        let before = rig.source.snapshot()
        #expect(before.effort == .low)
        #expect(before.effortOptions.map(\.label) == ["低", "高", "最大"])

        rig.defaults.set("max", forKey: ModelPreferences.effortKey)
        await rig.waitChanges(atLeast: 1)
        #expect(rig.source.snapshot().effort == .max)
    }

    // MARK: - 装配

    @Test("对话窗口接的是注入的共享计时对象(窗口与适配器同一份)")
    func windowSharesClocks() {
        let monitor = TurnClockMonitor()
        let controller = ChatWindowController(feed: ChatFeed(), voice: makeVoice(), clocks: monitor) { _, _, _ in }
        #expect(controller.clocks === monitor)
        // 没接(测试构造)自己造一份,不看着列表
        let plain = ChatWindowController(feed: ChatFeed(), voice: makeVoice()) { _, _, _ in }
        #expect(plain.clocks !== monitor)
    }

    @Test("装配:发话走打字入口带 via、停止接的是注入的那路;服务清单里是同一个对话服务实例")
    func wiring() async throws {
        let rig = try Rig()
        // wired 的发话与停止
        try rig.source.send(text: "手机说的一句", attachments: [])
        #expect(rig.sent == ["手机说的一句"] && rig.sentFiles == [[]])
        rig.source.stop()
        #expect(rig.stopped == 1)

        let wired = PhoneConversationSource.wired(
            feed: rig.feed, clocks: rig.clocks, permissions: rig.permissions,
            send: { _, _ in }, stop: {})
        let first = wired.services()
        let second = wired.services()
        #expect(first.count == 2 && second.count == 2)
        let service = try #require(first.first as? RemoteConversationService)
        #expect(second.first as? RemoteConversationService === wired.service) // 每次起服务端算一遍,拿到的都是同一份(去重表全机一份)
        #expect(first.first is any RegistrableRPCService)
        #expect(first.first is Vela_Remote_V1_ConversationService.SimpleServiceProtocol)
        #expect(first.last as? RemoteAttachmentService === second.last as? RemoteAttachmentService) // 附件的账也是全机一份
        #expect(first.last is RemoteAttachmentService)
    }
}
