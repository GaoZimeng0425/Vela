import Combine
import Foundation
import AgentCore
import SessionCore

/// 对话窗口的消息列表(ADR-0021):Agent 会话的完整视图,语音与文字发起的都在这里。
/// 纯数据,会话层产出、组装层渲染;运行器不认识界面。
/// 用 ObservableObject 而非 @Observable:AgentCore 的 `Observation` 类型会遮住同名系统模块。
///
/// 行从哪来(ADR-0033 第 11.5 节):跟着一场会话走(`follow`)之后,行、输入的标记、用量都从 `chat`、`inbox` 两个投影折出来,
/// 运行器不再往里推。投影的行照投影的次序;流式草稿、收尾提示、没发出去的话是界面自己的行,不进日志,挂在它产生时
/// 最后一条投影的行之后,草稿总是最后一行。显示的列表每次从这两份拼出来。
/// 切换期间(运行器还没接到投影上)照旧由运行器经标「切换期间」的入口一条条推,推进来的行记在同一份里;戊块删。
@MainActor
public final class ChatFeed: ObservableObject {
    /// 一轮输入从哪来(ADR-0024 4.7 第 2 条):语音、打字两种人说的,外加 Webhook、定时、任务结果三种事件
    public enum Source: String, Sendable, Equatable, Codable, CaseIterable {
        case voice, text, webhook, schedule, task
    }

    public enum ToolStatus: Sendable, Equatable, Codable {
        case running
        case ok(String)
        case failed(String)
    }

    public enum Kind: Sendable, Equatable, Codable {
        case user(String, Source)
        case assistant(String)
        case tool(callID: String, name: String, summary: String, status: ToolStatus)
        /// 提示行:已取消、出错、打断
        case notice(String)
        /// 事件来源标签:Webhook、定时触发的那一轮、任务结果回来时,在用户消息的位置显示一行(标题)
        case eventLabel(String, Source)
        /// 任务卡:数据在 `tasks` 里按任务号取,跟任务看板走
        case task(taskID: String)
    }

    /// 插队标记(ADR-0024 4.7 第 2 条、第 8 条):用户的话主 Agent 一收下就上屏标「待处理」(运行中插队的、
    /// 空闲时开头的这句都是),被读走或开轮后去掉;被停止作废的标「未处理」(不会自动再跑,要用户重说)。
    public enum InputMark: Sendable, Equatable {
        case pending
        case unprocessed
        /// 启动期两类 Agent 还没接上,入口先攒着(接上后发出,换成主 Agent 那边的显示)
        case unsent
    }

    public struct Message: Identifiable, Sendable, Equatable {
        public let id: Int
        public var kind: Kind
        /// 只有进了收件口的用户话才有
        public var mark: InputMark?

        init(id: Int, kind: Kind, mark: InputMark?) {
            self.id = id
            self.kind = kind
            self.mark = mark
        }

        /// 界面自己的行
        fileprivate init(_ local: LocalRow) {
            self.init(id: local.id, kind: local.kind, mark: local.mark)
        }
    }

    /// internal(set):任务卡扩展(ChatFeed+Tasks)要把派活那一行换成卡
    @Published public internal(set) var messages: [Message] = []
    /// 有一轮正在进行(窗口显示进行中;这时发送的话插队,不打断这一轮)
    @Published public private(set) var isRunning = false

    /// 正在流式写入的回复草稿(界面可先用轻量排版,完整回复到来再按 markdown 渲染)
    @Published public private(set) var draftID: Int?

    /// 任务卡的数据,按任务号(看板转交来的最新状态)
    @Published public internal(set) var tasks: [String: TaskEntry] = [:]

    /// 主 Agent 最近一次请求的输入用量(ADR-0026 第 3 节):标题栏那截「上下文 … · 缓存命中 …」的数据。
    /// 每收到一条带用量的模型回复刷新;nil = 没有数据,那一截不显示(刚启动、旧账没有用量)
    @Published public private(set) var latestReplyUsage: AgentCore.TokenUsage?

    /// 模型的上下文窗口(分母):从设置读,组装根接进来(Session 不依赖 Vela 的设置)
    public let contextWindow: Int

    /// 折出来的行,连同折它时留下的对照表;切换期间是运行器推进来的
    private var board = ChatState()

    /// 界面自己的行(不进日志):`anchor` 是它产生时最后一条投影的行(nil = 那时一条都还没有)
    fileprivate struct LocalRow {
        let id: Int
        var kind: Kind
        var mark: InputMark?
        var anchor: Int?
        /// 「待发送」那条的记号(入口自己的编号)
        var key: String?
    }

    private var local: [LocalRow] = []
    /// 界面自己的行用负数行号,与投影的行不撞
    private var nextLocalID = -1
    private var draft: LocalRow?
    /// 运行器报的「开了一轮」
    private var running = false
    private var usage: AgentCore.TokenUsage?

    /// 跟着的会话:行、标记、用量都从这里来;nil = 没跟(切换期间,或还没接上)
    private struct Followed {
        let session: SessionLog
        let chat: SessionProjectionHandle<ChatProjection>
        let inbox: SessionProjectionHandle<InboxProjection>
        let registration: SessionStoreRegistration
    }

    private var followed: Followed?
    private let gate = RefreshGate()
    /// 上次从投影读到的行(认出「这一步的回复落定了」)
    private var knownRowIDs: Set<Int> = []
    /// 已入账的输入;还在收件口里(排队,或读走了还没入账)的输入
    private var recorded: Set<String> = []
    private var waiting: Set<String> = []
    /// 切换期间的标记:行号 → 标记
    private var rowMarks: [Int: InputMark] = [:]
    /// 启动回填不显示的更早的行
    private var hidden: Set<Int> = []
    private var showsDividers = true

    /// - Parameter contextWindow: 模型的上下文窗口(ADR-0026 第 3 节;设置项 `vela.model.contextWindow`,默认 1000000)
    public init(contextWindow: Int = 1_000_000) {
        self.contextWindow = max(1, contextWindow)
    }

    // MARK: - 拼显示的列表

    /// 投影的行照次序,界面自己的行挂在各自的锚后面,草稿收尾
    private func render() {
        var next: [Message] = []
        var after = local.isEmpty ? [:] : Dictionary(grouping: local, by: \.anchor)
        next += (after.removeValue(forKey: nil) ?? []).map { Message($0) }
        for row in board.rows {
            if !hidden.contains(row.id), showsDividers || row.kind != .notice(Self.compactedDivider) {
                next.append(Message(id: row.id, kind: row.kind, mark: mark(for: row)))
            }
            if let anchored = after.removeValue(forKey: row.id) { next += anchored.map { Message($0) } }
        }
        if let draft { next.append(Message(draft)) }
        if next != messages { messages = next }
        if draftID != draft?.id { draftID = draft?.id }
        if isRunning != running { isRunning = running }
        if latestReplyUsage != usage { latestReplyUsage = usage }
    }

    /// 一行的标记:只有从收件口来的用户话有。已入账的没有;还在收件口里(排队,或读走了还没入账)的是「待处理」;
    /// 既没入账、也不在收件口里的是被停止作废的,「未处理」。切换期间用运行器报的
    private func mark(for row: ChatRow) -> InputMark? {
        guard followed != nil else { return rowMarks[row.id] }
        guard let id = row.inputID else { return nil }
        if recorded.contains(id) { return nil }
        return waiting.contains(id) ? .pending : .unprocessed
    }

    private func addLocal(_ kind: Kind, mark: InputMark? = nil, key: String? = nil) {
        local.append(LocalRow(id: nextLocalID, kind: kind, mark: mark, anchor: board.rows.last?.id, key: key))
        nextLocalID -= 1
        render()
    }

    // MARK: - 跟着投影走

    /// 跟着一场会话的投影走(启动回填与切回旧对话都从这里进):之后行的增减与内容、输入的标记、用量都从投影来。
    /// 已经在列表上的界面自己的行排在这次回填的行之后。`limit` 给了只显示最后那么多行(启动回填,更早的在会话记录里),
    /// `dividers` 关着不出压缩的分隔行。投影晚于事件流登记也不怕:第一次读会把整段日志折齐
    public func follow(_ session: SessionLog, chat: SessionProjectionHandle<ChatProjection>,
                       inbox: SessionProjectionHandle<InboxProjection>, registry: SessionProjectionRegistry,
                       limit: Int? = nil, dividers: Bool = true) throws {
        unfollow()
        followed = Followed(session: session, chat: chat, inbox: inbox, registration: registry.onChanged { [gate, weak self] log, key, _, _ in
            // 在登记处的锁内跑:只留一个记号,读投影与改列表都回到主线程做
            guard log === session, key == ChatProjection.key || key == InboxProjection.key else { return }
            gate.schedule { _ = try? self?.refresh() }
        })
        try refresh()
        let last = board.rows.last?.id
        for index in local.indices { local[index].anchor = last }
        hidden = limit.map { limit in Set(board.rows.prefix(max(0, board.rows.count - limit)).map(\.id)) } ?? []
        showsDividers = dividers
        render()
    }

    /// 不再跟着会话:列表留着眼下的样子
    public func unfollow() {
        followed?.registration.cancel()
        followed = nil
    }

    /// 清空:换一场会话之前调(重新开始、切回旧对话)
    public func reset() {
        unfollow()
        board = ChatState()
        local = []
        draft = nil
        running = false
        usage = nil
        knownRowIDs = []
        recorded = []
        waiting = []
        rowMarks = [:]
        hidden = []
        showsDividers = true
        render()
    }

    /// 两个投影有变了:重读一遍。新出了回复行或调用行,说明正在流式写的那条回复落定了,草稿撤掉
    private func refresh() throws {
        guard let followed else { return }
        let chat = try followed.chat.stateOf(followed.session)
        let inbox = try followed.inbox.stateOf(followed.session)
        let landed = chat.rows.contains { row in
            if knownRowIDs.contains(row.id) { return false }
            if case .assistant = row.kind { return true }
            if case .tool = row.kind { return true }
            return false
        }
        board = chat
        recorded = chat.recordedInputs
        waiting = Set((inbox.queues.nextTurn + inbox.queues.nextStep + inbox.claim.pending + inbox.claim.interrupted).map(\.id))
        knownRowIDs = Set(chat.rows.map(\.id))
        usage = chat.latestUsage
        if landed { draft = nil }
        render()
    }

    // MARK: - 一轮

    /// 一轮开始:之后收到的话算插队。跟着投影时由运行器在起跑前报
    public func turnBegan() {
        dropDraft()
        running = true
        render()
    }

    /// 循环的播报:思考开新草稿位、文字增量写草稿。
    /// 流式与进行时的事件要到结算才落日志,消息事件改订阅投影(ADR-0028:接谁不接谁由注册决定)
    public func handle(_ event: Thinking) {
        dropDraft()
    }

    public func handle(_ event: TextDelta) {
        if let current = draft, case .assistant(let text) = current.kind {
            draft?.kind = .assistant(text + event.text)
        } else {
            draft = LocalRow(id: nextLocalID, kind: .assistant(event.text), mark: nil, anchor: board.rows.last?.id, key: nil)
            nextLocalID -= 1
        }
        render()
    }

    /// 结尾:按结局出一行提示(已取消、出错、已打断、到步数上限、原地打转、输出被截断);完成、改写不额外出提示。
    /// 这些提示是运行器的界面态,不进日志
    public func endTurn(_ outcome: JournalEntry.SessionEnd.Outcome, reason: String?) {
        switch outcome {
        case .denied: addNotice("已取消" + (reason.map { ":\($0)" } ?? ""))
        case .failed: addNotice("出错" + (reason.map { ":\($0)" } ?? ""))
        case .interrupted: addNotice("已打断")
        case .rewritten: addNotice("已改写选中文字")
        case .stepLimit: addNotice("到步数上限了")
        case .stuck: addNotice("原地打转,先停下了")
        case .truncated: addNotice("输出被截断")  // 已写的内容照常上屏,这里只出一行提示(ADR-0026 4.2)
        case .done, .empty: break
        }
        dropDraft()
        running = false
        render()
    }

    /// 标题栏的状态行(ADR-0026 第 3 节):「在线 · 上下文 24K/1M · 缓存命中 88%」。
    /// 上下文 = 主 Agent 最近一次请求的输入(含命中缓存的部分);缓存命中 = 输入里命中缓存的占比;
    /// 没有数据的那一截不显示。窗口值经初始化参数接进来
    public var statusLine: String {
        var parts = [isRunning ? "正在处理…" : "在线"]
        if let usage = latestReplyUsage {
            parts.append("上下文 \(TokenCount.short(usage.input))/\(TokenCount.short(contextWindow))")
            if let cached = usage.cachedInput, usage.input > 0 {
                let percent = Int((Double(cached) / Double(usage.input) * 100).rounded())
                parts.append("缓存命中 \(percent)%")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// 丢掉还没等到回复入账的草稿:那一半不入账(吐字后断流、重试或出错收尾,ADR-0026 4.1),不留成一条像是说完了的话。
    /// 被打断的半句先由循环入账、草稿随之落成消息(ADR-0026 4.3),到这里已经没有草稿,不受影响
    private func dropDraft() {
        guard draft != nil else { return }
        draft = nil
        render()
    }

    // MARK: - 界面自己的行

    /// 外部提示行(如文字消息没发出去)
    public func addNotice(_ text: String) {
        addLocal(.notice(text))
    }

    /// 启动期入口攒着的话:先上屏标「待发送」,`id` 是入口自己的编号
    public func addUnsentInput(id: String, text: String, source: Source) {
        addLocal(.user(text, source), mark: .unsent, key: id)
    }

    /// 攒着的话没发出去(启动超时、事件日志没收下):「待发送」改标「未处理」;没有这条返回 false
    @discardableResult
    public func markUnsentUnprocessed(id: String) -> Bool {
        guard let index = local.firstIndex(where: { $0.key == id }) else { return false }
        local[index].mark = .unprocessed
        render()
        return true
    }

    /// 攒着的话发出去了:撤下「待发送」那条(主 Agent 收下后在收件口里重新出行)
    public func removeUnsentInput(id: String) {
        guard let index = local.firstIndex(where: { $0.key == id }) else { return }
        local.remove(at: index)
        render()
    }

    /// 重新开始(ADR-0024 4.3 第 7 条):旧账归档,列表清空,只留一行提示
    public func startOver() {
        reset()
        addNotice("已重新开始:旧的归档,照常保留 30 天")  // 另起一本账:标题栏那截等新账有了带用量的回复再显示
    }

    /// 压缩点处的分隔行:`chat` 投影在每次压缩成功处加一行(ADR-0033 第 11.5 节);启动回填不显示分隔,切回旧对话才显示
    public nonisolated static let compactedDivider = "以上内容已压缩成摘要"

    // MARK: - 切换期间:运行器一条条推(戊块删)

    /// 开一轮:用户这句上屏。主 Agent 是一本长期会话,不再插「新对话」分隔(ADR-0024 第 7 节修订 ADR-0021)。
    /// 事件开的一轮(Webhook、定时、任务结果):在用户消息的位置出一行来源标签,`text` 是标签标题
    public func startTurn(_ text: String, source: Source) {
        push(source.isPerson ? .user(text, source) : .eventLabel(text, source))
        turnBegan()
    }

    /// 切换期间循环的播报(已退役,ADR-0033):日志追加落成消息
    public func handle(_ event: Appended) {
        if let item = event.entry.item { push(item) }
        // 标题栏用量(ADR-0026 第 3 节):每收到一条带用量的模型回复刷新
        if let usage = event.entry.usage { self.usage = usage }
        render()
    }

    /// 切换期间循环的播报(已退役,ADR-0033):读进的输入标已读
    public func handle(_ event: InputRead) {
        if let row = board.inputRow[event.message.id] {
            rowMarks[row] = nil
        } else {
            push(.user(event.message.text))  // 不是从窗口进格的(没上过屏):照常上屏
        }
        render()
    }

    /// 压缩入账(替换条目、压缩记录)不进给人看的原样投影:给它也不显示
    public func handle(_ event: CompactionAppended) {}

    /// 用户的话主 Agent 收下即上屏(运行中插队的、空闲时开头的这句都是),标「待处理」
    public func addPendingInput(id: String, text: String, source: Source) {
        rowMarks[push(.user(text, source), inputID: id)] = .pending
        render()
    }

    /// 已在屏上的输入开新的一轮(开头的这句、排队格里取出的插话):只去掉标记,不再上屏一次。
    /// 返回屏上已经没有的输入 id:列表被清过(重新开始、切回旧对话),调用方照常上屏补一行
    @discardableResult
    public func startQueuedTurn(inputIDs: [String]) -> [String] {
        let lost = inputIDs.filter { board.inputRow[$0] == nil }
        for id in inputIDs { if let row = board.inputRow[id] { rowMarks[row] = nil } }
        turnBegan()
        return lost
    }

    /// 没进主 Agent 就被丢弃的输入:人说的原话上屏、事件出来源标签,都标「未处理」
    public func addDiscardedInput(text: String, source: Source) {
        rowMarks[push(source.isPerson ? .user(text, source) : .eventLabel(text, source))] = .unprocessed
        render()
    }

    /// 被停止作废:标「未处理」
    public func markInputsUnprocessed(_ ids: [String]) {
        for id in ids { if let row = board.inputRow[id] { rowMarks[row] = .unprocessed } }
        render()
    }

    /// 启动回填最多上屏几条消息:长期会话的账很长,全上屏既慢又没人往回翻那么远;更早的在会话记录里
    public static let seedMessageLimit = 200

    /// 切换期间的启动回填:`unread` 是上次进了收件口却没读到的话,按来源显示、标「未处理」接在后面。
    /// 回填前已经上屏的(拼账还在后台时就来了的输入)排在回填的历史之后
    public func seed(_ conversation: Conversation, unread: [JournalEntry.InboxNote] = []) {
        // 标题栏用量(ADR-0026 第 3 节):只取主 Agent 自己那本账上最近一条带用量的回复;没有就不显示那一截
        usage = conversation.entries.reversed().first { $0.usage != nil }?.usage
        var history = ChatState(nextID: board.nextID)
        for item in conversation.items { fold(item, into: &history) }
        if history.rows.count > Self.seedMessageLimit { history.rows.removeFirst(history.rows.count - Self.seedMessageLimit) }
        for note in unread {
            let label = EventInputLabel.parse(note.text)
            if let label, !label.source.isPerson {
                rowMarks[history.append(.eventLabel(label.title, label.source))] = .unprocessed
            } else {
                let body = label?.body ?? note.text
                rowMarks[history.append(.user(Self.said(in: body) ?? body, note.source.isPerson ? note.source : .text))] = .unprocessed
            }
        }
        board.rows = history.rows + board.rows
        board.nextID = history.nextID
        dropDraft()
        render()
    }

    /// 切换期间切回旧对话(/resume,ADR-0032):列表清空,整本历史上屏(原样投影,不设条数上限——压缩前的原话也在),
    /// 每次压缩成功处(被盖住的最后一条原话之后)加一行分隔,最后一行提示
    public func showHistory(_ conversation: Conversation, notice: String) {
        usage = conversation.entries.reversed().first { $0.usage != nil }?.usage  // 切回的那本成了当前账
        var history = ChatState()
        let dividers = Self.compactionDividers(conversation)
        for entry in conversation.entries {
            guard case .item(let item, .append) = entry.kind else { continue }
            fold(item, into: &history)
            if dividers.contains(entry.seq) { history.append(.notice(Self.compactedDivider)) }
        }
        history.append(.notice(notice))
        board = history
        local = []
        rowMarks = [:]
        dropDraft()
        render()
    }

    /// 切换期间每次压缩成功盖住的最后一条原话(append 起源)的账序号:切回旧对话回填时在它后面加分隔行
    private static func compactionDividers(_ conversation: Conversation) -> Set<Int> {
        let appended = Set(conversation.entries.compactMap { entry -> Int? in
            if case .item(_, .append) = entry.kind { entry.seq } else { nil }
        })
        return Set(conversation.entries.compactMap { entry -> Int? in
            guard case .compactionSummary(let summary) = entry.kind else { return nil }
            return summary.covered.filter(appended.contains).max()
        })
    }

    /// 切换期间入账的一条:与折投影同一条规矩,作用在当前列表上
    private func push(_ item: ConversationItem) {
        switch item {
        case .user(let text):
            push(ChatProjection.kind(for: text))
        case .observation:
            break
        case .assistant(let message):
            dropDraft()
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { push(.assistant(text)) }
            for call in message.calls {
                push(.tool(callID: call.id, name: call.name, summary: call.argumentSummary, status: .running))
            }
        case .toolResult(let callID, _, let result):
            board.settle(result, callID: callID)
        }
    }

    /// 切换期间回读的一条
    private func fold(_ item: ConversationItem, into history: inout ChatState) {
        switch item {
        case .user(let text):
            history.append(ChatProjection.kind(for: text))
        case .observation:
            break
        case .assistant(let message):
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { history.append(.assistant(text)) }
            for call in message.calls {
                history.append(.tool(callID: call.id, name: call.name, summary: call.argumentSummary, status: .running))
            }
        case .toolResult(let callID, _, let result):
            history.settle(result, callID: callID)
        }
    }

    /// 切换期间接在末尾一行;返回行号
    @discardableResult
    private func push(_ kind: Kind, inputID: String? = nil) -> Int {
        board.append(kind, inputID: inputID)
    }

    // MARK: - 回读

    /// 「用户说:「…」」消息里的原话(可多行;去掉其后的「用户指了」段落);不是这种格式返回 nil。
    nonisolated static func said(in text: String) -> String? {
        let cut = ["\n用户指了", "\n" + MainAgentInput.skillHeader, "\n" + MainAgentInput.selectionHeader].compactMap { text.range(of: $0)?.lowerBound }.min()
        let body = cut.map { String(text[..<$0]) } ?? text
        let prefix = "用户说:「", suffix = "」"
        guard body.hasPrefix(prefix), body.hasSuffix(suffix), body.count >= prefix.count + suffix.count else { return nil }
        return String(body.dropFirst(prefix.count).dropLast(suffix.count))
    }
}

/// 把线程上来的「投影变了」并成主线程上的一次刷新:监听在登记处的锁内跑,只占一个记号
private final class RefreshGate: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var scheduled = false

    func schedule(_ refresh: @escaping @MainActor @Sendable () -> Void) {
        let first = lock.withLock {
            defer { scheduled = true }
            return !scheduled
        }
        guard first else { return }
        Task { @MainActor in
            // 先让出记号再刷新:刷新途中又来的变更会再排一次
            lock.withLock { scheduled = false }
            refresh()
        }
    }
}
