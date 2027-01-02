import AgentCore
import Combine
import Foundation
import SessionCore

/// 对话窗口的消息列表(ADR-0021):Agent 会话的完整视图,语音、打字与手机发起的都在这里。
/// 纯数据,会话层产出、组装层渲染;运行器不认识界面。
/// 用 ObservableObject 而非 @Observable:AgentCore 的 `Observation` 类型会遮住同名系统模块。
///
/// 行从哪来(ADR-0033 第 11.5 节):跟着一场会话走(`follow`)之后,行、输入的标记、用量都从 `chat`、`inbox` 两个投影折出来,
/// 运行器不往里推。投影的行照投影的次序;流式草稿、收尾提示、没发出去的话是界面自己的行,不进日志,挂在它产生时
/// 最后一条投影的行之后,草稿总是最后一行。显示的列表每次从这两份拼出来。
@MainActor
public final class ChatFeed: ObservableObject {
    /// 一轮输入从哪来(ADR-0024 4.7 第 2 条;ADR-0036 第 3.4 节):语音、打字、手机三种人说的,外加 Webhook、定时、任务结果、插件四种事件
    public enum Source: String, Sendable, Equatable, Codable, CaseIterable {
        case voice, text, phone, webhook, schedule, task, plugin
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

        /// 下面写不写时间:人说的话、回复、来源标签写;过程里的行、任务卡、提示不写
        var showsTime: Bool {
            switch self {
            case .user, .assistant, .eventLabel: true
            case .tool, .task, .notice: false
            }
        }
    }

    /// 插队标记(ADR-0024 4.7 第 2 条、第 8 条):用户的话主 Agent 一收下就上屏标「待处理」(运行中插队的、
    /// 空闲时开头的这句都是),被读走或开轮后去掉;被停止作废、或那一轮没回上的标「未处理」(不会自动再跑,要用户重说)。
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
        /// 写在这条下面的时刻:用户的话、事件是收下的那一刻,回复是写完的那一刻。不写时间的行、读不到时刻的为 nil
        public let time: Date?
        /// 用户的话带的附件
        public let attachments: [ChatAttachment]
        /// 被打断的半句回复(ADR-0059 第二批):下面标「已打断」
        public let interrupted: Bool
        /// 工具行:这次调用从下达到结果落地用了几毫秒(ADR-0059 第二批);还在跑、读不到时刻的为 nil
        public let durationMs: Int64?
        /// 一轮的合计(ADR-0059 第二批):只在这一轮最后一条回复行上
        public let turn: TurnSummary?
        /// 这一行来自哪条事件(ADR-0059 第四批「从这里另开一条对话」按它找分叉点);界面自己的行没有
        public let seq: Int?
        /// 工具行:结果带的卡(ADR-0069)
        public let card: ToolCard?
        /// 提示行点开的文件(梦境那一篇,ADR-0068);多数提示没有
        public let opens: URL?

        init(id: Int, kind: Kind, mark: InputMark?, time: Date? = nil, attachments: [ChatAttachment] = [],
             interrupted: Bool = false, durationMs: Int64? = nil, turn: TurnSummary? = nil, seq: Int? = nil, card: ToolCard? = nil, opens: URL? = nil) {
            self.opens = opens
            self.attachments = attachments
            self.id = id
            self.kind = kind
            self.mark = mark
            self.time = kind.showsTime ? time : nil
            self.interrupted = interrupted
            self.durationMs = durationMs
            self.turn = turn
            self.seq = seq
            self.card = card
        }

        /// 界面自己的行
        fileprivate init(_ local: LocalRow) {
            self.init(id: local.id, kind: local.kind, mark: local.mark, time: local.time, attachments: local.attachments,
                      opens: local.opens)
        }
    }

    /// internal(set):任务卡扩展(ChatFeed+Tasks)要把派活那一行换成卡
    @Published public internal(set) var messages: [Message] = []
    /// 有一轮正在进行(窗口显示进行中;这时发送的话插队,不打断这一轮)
    @Published public private(set) var isRunning = false
    /// 按了停止、正在跑的那一轮还没收完尾
    @Published public private(set) var isStopping = false

    /// 当前对话的编号(nil = 还没接上对话,刚启动):代里的 `conversation_id`(ADR-0036),手机端凭它认出换了一场对话
    public var conversationID: String? { followed?.session.id }

    /// 正在流式写入的回复草稿(界面可先用轻量排版,完整回复到来再按 markdown 渲染)
    @Published public private(set) var draftID: Int?

    /// 任务卡的数据,按任务号(看板转交来的最新状态)
    @Published public internal(set) var tasks: [String: TaskEntry] = [:]

    /// 启动时还没取到的部分:上一场对话、看板上的任务。取到之前列表空着不等于没有,界面出骨架屏;
    /// 由组装根在启动时放上、取完摘掉(取不到也摘),别处建的列表一开始就是取完的
    public enum LoadingPart: Sendable { case messages, tasks }
    @Published public var loading: Set<LoadingPart> = []

    /// 主 Agent 最近一次请求的输入用量(ADR-0026 第 3 节):顶栏容量条(contextUsage)的数据。
    /// 每收到一条带用量的模型回复刷新;nil = 没有数据,那一列不显示(刚启动、旧账没有用量)
    @Published public private(set) var latestReplyUsage: AgentCore.TokenUsage?

    /// 模型的上下文窗口(分母):从设置读,组装根接进来(Session 不依赖 Vela 的设置)
    @Published public private(set) var contextWindow: Int

    /// 折出来的行,连同折它时留下的对照表
    private var board = ChatState()

    /// 界面自己的行(不进日志):`anchor` 是它产生时最后一条投影的行(nil = 那时一条都还没有)
    fileprivate struct LocalRow {
        let id: Int
        var kind: Kind
        var mark: InputMark?
        var anchor: Int?
        /// 「待发送」那条的记号(入口自己的编号)
        var key: String?
        /// 放上来的时刻,上次进程留下的输入是它那条事件的;读不到的、还没写完的草稿为 nil
        var time: Date?
        var attachments: [ChatAttachment] = []
        var opens: URL?
    }

    private var local: [LocalRow] = []
    /// 界面自己的行用负数行号,与投影的行不撞
    private var nextLocalID = -1
    private var draft: LocalRow?
    /// 运行器报的「开了一轮」
    private var running = false
    private var usage: AgentCore.TokenUsage?

    /// 跟着的会话:行、标记、用量都从这里来;nil = 还没接上
    private struct Followed {
        let session: SessionLog
        let chat: SessionProjectionHandle<ChatProjection>
        let inbox: SessionProjectionHandle<InboxProjection>
    }

    private var followed: Followed?
    private var following: ProjectionFollow?
    /// 上次从投影读到的行(认出「这一步的回复落定了」)
    private var knownRowIDs: Set<Int> = []
    /// 已入账的输入;还在收件口里(排队,或读走了还没入账)的输入
    private var recorded: Set<String> = []
    private var waiting: Set<String> = []
    /// 入了账、但那一轮没回上的输入(ADR-0026 4.4):标「未处理」
    private var unanswered: Set<String> = []
    /// 启动回填不显示的更早的行
    private var hidden: Set<Int> = []
    private var showsDividers = true
    private let now: @MainActor () -> Date

    /// - Parameters:
    ///   - contextWindow: 模型的上下文窗口(ADR-0026 第 3 节;设置项 `vela.model.contextWindow`,默认 1000000)
    ///   - now: 此刻(界面自己放上去的行用它当时刻;测试换掉)
    public init(contextWindow: Int = 1_000_000, now: @escaping @MainActor () -> Date = { Date() }) {
        self.contextWindow = max(1, contextWindow)
        self.now = now
    }

    /// 换了决策模型:分母跟着换
    public func setContextWindow(_ tokens: Int) {
        contextWindow = max(1, tokens)
    }

    // MARK: - 拼显示的列表

    /// 投影的行照次序,界面自己的行挂在各自的锚后面,草稿收尾
    private func render() {
        var next: [Message] = []
        var after = local.isEmpty ? [:] : Dictionary(grouping: local, by: \.anchor)
        next += (after.removeValue(forKey: nil) ?? []).map { Message($0) }
        for row in board.rows {
            if !hidden.contains(row.id), showsDividers || row.kind != .notice(Self.compactedDivider) {
                next.append(Message(id: row.id, kind: row.kind, mark: mark(for: row), time: row.time.map(Self.date),
                                    attachments: row.attachments ?? [], interrupted: row.interrupted == true,
                                    durationMs: row.durationMs, turn: row.turn, seq: row.seq, card: row.card))
            }
            if let anchored = after.removeValue(forKey: row.id) { next += anchored.map { Message($0) } }
        }
        // 草稿还可能是「不用说」的记号时先不上屏,免得闪一下又消失
        var shown = draft
        if case .assistant(let text) = draft?.kind, SilentReply.mayBecomeMarker(text) { shown = nil }
        if let shown { next.append(Message(shown)) }
        if next != messages { messages = next }
        if draftID != shown?.id { draftID = shown?.id }
        if isRunning != running { isRunning = running }
        if !running, isStopping { isStopping = false }
        if latestReplyUsage != usage { latestReplyUsage = usage }
    }

    /// 一行的标记:只有从收件口来的用户话有。已入账的没有(那一轮没回上的除外);还在收件口里(排队,或读走了还没入账)
    /// 的是「待处理」;既没入账、也不在收件口里的是被停止作废的,「未处理」
    private func mark(for row: ChatRow) -> InputMark? {
        guard let id = row.inputID else { return nil }
        if unanswered.contains(id) { return .unprocessed }
        if recorded.contains(id) { return nil }
        return waiting.contains(id) ? .pending : .unprocessed
    }

    /// 事件的时刻(Unix 毫秒)
    private static func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    private func addLocal(_ kind: Kind, mark: InputMark? = nil, key: String? = nil, time: Date? = nil,
                          attachments: [InputAttachment] = [], opens: URL? = nil) {
        local.append(LocalRow(id: nextLocalID, kind: kind, mark: mark, anchor: board.rows.last?.id, key: key, time: time,
                              attachments: attachments.map { ChatAttachment(file: $0, image: nil) }, opens: opens))
        nextLocalID -= 1
        render()
    }

    // MARK: - 跟着投影走

    /// 启动回填最多上屏几行:长期会话的账很长,全上屏既慢又没人往回翻那么远;更早的在会话记录里
    public static let seedMessageLimit = 200

    /// 跟着一场会话的投影走(启动回填与切回旧对话都从这里进):之后行的增减与内容、输入的标记、用量都从投影来。
    /// 已经在列表上的界面自己的行排在这次回填的行之后。`limit` 给了只显示最后那么多行(启动回填,更早的在会话记录里),
    /// `dividers` 关着不出压缩的分隔行。投影晚于事件流登记也不怕:第一次读会把整段日志折齐
    public func follow(_ session: SessionLog, chat: SessionProjectionHandle<ChatProjection>,
                       inbox: SessionProjectionHandle<InboxProjection>, registry: SessionProjectionRegistry,
                       limit: Int? = nil, dividers: Bool = true) throws {
        unfollow()
        followed = Followed(session: session, chat: chat, inbox: inbox)
        following = ProjectionFollow(registry: registry, session: session, keys: [ChatProjection.key, InboxProjection.key]) { [weak self] in
            _ = try? self?.refresh()
        }
        try refresh()
        let last = board.rows.last?.id
        for index in local.indices { local[index].anchor = last }
        hidden = limit.map { limit in Set(board.rows.prefix(max(0, board.rows.count - limit)).map(\.id)) } ?? []
        showsDividers = dividers
        render()
    }

    /// 不再跟着会话:列表留着眼下的样子
    public func unfollow() {
        following?.cancel()
        following = nil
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
        unanswered = []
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

    /// 手动停止时报的;没有一轮在跑就不算。这一轮收尾时撤掉
    func turnStopping() {
        if running, !isStopping { isStopping = true }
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

    /// 一轮怎么收的尾(运行器报的):决定出不出提示行
    public enum Ending: Sendable, Equatable {
        case done, empty, rewritten, denied, failed, interrupted, stepLimit, stuck, truncated
    }

    /// 结尾:按结局出一行提示(已取消、出错、已打断、到步数上限、原地打转、输出被截断);完成、改写不额外出提示。
    /// 这些提示是运行器的界面态,不进日志
    public func endTurn(_ outcome: Ending, reason: String?) {
        switch outcome {
        case .denied: addNotice("已取消" + (reason.map { ":\($0)" } ?? ""))
        case .failed: addNotice("出错" + (reason.map { ":\($0)" } ?? ""))
        case .interrupted: addNotice("已打断")
        case .rewritten: addNotice("已改写选中文字")
        case .stepLimit: addNotice("到步数上限了")
        case .stuck: addNotice("原地打转,先停下了")
        case .truncated: addNotice("输出被截断") // 已写的内容照常上屏,这里只出一行提示(ADR-0026 4.2)
        case .done, .empty: break
        }
        dropDraft()
        running = false
        // 收尾时把两个投影重读一遍:「已入账」只改投影的状态、不改它的行,列表不会为它自己刷新——
        // 被打断的那一轮后面没有新行,读走进账的那句会一直停在「待处理」
        try? refresh()
    }

    /// 顶栏容量条的数据;没有带用量的回复时是 nil,那一列不显示
    public var contextUsage: ContextUsage? {
        latestReplyUsage.map { usage in
            var percent: Int?
            if let cached = usage.cachedInput, usage.input > 0 {
                percent = Int((Double(cached) / Double(usage.input) * 100).rounded())
            }
            return ContextUsage(used: usage.input, window: contextWindow, cachedPercent: percent)
        }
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
    /// `opens`:点这一行打开的文件
    public func addNotice(_ text: String, opens: URL? = nil) {
        addLocal(.notice(text), opens: opens)
    }

    /// 没进主 Agent 就被丢弃的输入(如上次进程留下、没来得及跑的事件):人说的原话上屏、事件出来源标签,都标「未处理」。
    /// - Parameter recordedAt: 那条事件的时刻(Unix 秒);不是正数的当读不到,不写时间
    public func addUnprocessedInput(text: String, source: Source, recordedAt: TimeInterval,
                                    attachments: [InputAttachment] = []) {
        addLocal(source.isPerson ? .user(text, source) : .eventLabel(text, source), mark: .unprocessed,
                 time: recordedAt > 0 ? Date(timeIntervalSince1970: recordedAt) : nil, attachments: attachments)
    }

    /// 这一轮读进账的用户的话没得到回应(ADR-0026 4.4):标「未处理」,不自动重跑,由用户重说
    public func markInputsUnprocessed(_ ids: [String]) {
        unanswered.formUnion(ids)
        render()
    }

    /// 还在备料(转图)的话:先上屏,返回行号;收下或放弃时用 `removeLocalRow` 拿掉
    func addPreparingInput(text: String, source: Source, attachments: [InputAttachment], mark: InputMark) -> Int {
        let id = nextLocalID
        addLocal(.user(text, source), mark: mark, time: now(), attachments: attachments)
        return id
    }

    func markLocalRow(_ id: Int, _ mark: InputMark) {
        guard let index = local.firstIndex(where: { $0.id == id }) else { return }
        local[index].mark = mark
        render()
    }

    /// 撤下与重读投影在同一次上屏里:收下的那句,投影的通知要下一个主线程任务才到,只撤不读的话中间有一拍这句话哪儿都没有
    func removeLocalRow(_ id: Int) {
        local.removeAll { $0.id == id }
        if followed == nil || (try? refresh()) == nil { render() }
    }

    /// 启动期入口攒着的话:先上屏标「待发送」,`id` 是入口自己的编号
    public func addUnsentInput(id: String, text: String, source: Source, attachments: [InputAttachment] = []) {
        addLocal(.user(text, source), mark: .unsent, key: id, time: now(), attachments: attachments)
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
        addNotice("已重新开始:旧的归档,照常保留 30 天") // 另起一本账:标题栏那截等新账有了带用量的回复再显示
    }

    /// 压缩点处的分隔行:`chat` 投影在每次压缩成功处加一行(ADR-0033 第 11.5 节);启动回填不显示分隔,切回旧对话才显示
    public nonisolated static let compactedDivider = "以上内容已压缩成摘要"

    // MARK: - 回读

    /// 「用户说:「…」」消息里的原话(可多行;去掉其后的「用户指了」段落);不是这种格式返回 nil。
    nonisolated static func said(in text: String) -> String? {
        let heads = [MainAgentInput.skillHeader, MainAgentInput.selectionHeader]
        var cuts = (["\n用户指了"] + heads.map { "\n" + $0 }).compactMap { text.range(of: $0)?.lowerBound }
        // 附件那段认整段段头(连着原话的「」」与冒号):用户自己的话里可以有一行以这几个字开头
        if let attached = text.range(of: "」\n\(MainAgentInput.attachmentHeader):") { cuts.append(text.index(after: attached.lowerBound)) }
        let body = cuts.min().map { String(text[..<$0]) } ?? text
        let prefix = "用户说:「", suffix = "」"
        guard body.hasPrefix(prefix), body.hasSuffix(suffix), body.count >= prefix.count + suffix.count else { return nil }
        return String(body.dropFirst(prefix.count).dropLast(suffix.count))
    }
}

/// 时刻写给人看的样子,整个应用只在这里写。24 小时制,日子按公历与给的时区算
public enum MessageTime {
    /// 消息下面的:今天「14:32」,昨天「昨天 14:32」,今年更早「12月22日 14:32」,往年「2025年12月22日 14:32」
    public static func label(_ time: Date, now: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let calendar = calendar(timeZone)
        let today = calendar.startOfDay(for: now)
        if time >= today { return clock(time, calendar) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), time >= yesterday { return "昨天 " + clock(time, calendar) }
        let year = calendar.component(.year, from: time)
        return (year == calendar.component(.year, from: now) ? "" : "\(year)年") + stamp(time, timeZone: timeZone)
    }

    /// 写下以后不再改的地方用的(「已切回 12月15日 14:30 的对话」):不说「昨天」,过了零点也不会错
    public static func stamp(_ time: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        let calendar = calendar(timeZone)
        let day = calendar.dateComponents([.month, .day], from: time)
        return "\(day.month ?? 1)月\(day.day ?? 1)日 " + clock(time, calendar)
    }

    private static func calendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static func clock(_ time: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: time)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}
