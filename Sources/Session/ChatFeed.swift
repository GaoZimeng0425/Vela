import Combine
import Foundation
import AgentCore

/// 对话窗口的消息列表(ADR-0021):Agent 会话的完整视图,语音与文字发起的都在这里。
/// 纯数据,会话层产出、组装层渲染;`MainAgentRunner` 往里推事件,不认识界面。
/// 用 ObservableObject 而非 @Observable:AgentCore 的 `Observation` 类型会遮住同名系统模块。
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
    /// 空闲时开头的这句都是),被读走或开轮后去掉;被停止作废、或崩溃前没读到的标「未处理」(不会自动再跑,要用户重说)。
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
    @Published public private(set) var latestReplyUsage: TokenUsage?

    /// 模型的上下文窗口(分母):从设置读,组装根接进来(Session 不依赖 Vela 的设置)
    public let contextWindow: Int

    private var nextID = 0
    /// 上过屏的用户话:事件 id → 消息 id。读走之后也在(只是摘了标记):一轮没回上时要能回头标「未处理」(ADR-0026 4.4);
    /// 重新开始、切回旧对话时清掉(那时列表被清过,同 id 的输入按「丢了」重新上屏)
    private var inputMessageIDs: [String: Int] = [:]
    /// 启动期入口攒着的话:入口编号 → 消息 id
    private var unsentMessageIDs: [String: Int] = [:]
    /// 本步流式回复草稿所在的位置(收到完整回复时替换)
    private var draftIndex: Int? {
        didSet { draftID = draftIndex.map { messages[$0].id } }
    }

    /// - Parameter contextWindow: 模型的上下文窗口(ADR-0026 第 3 节;设置项 `vela.model.contextWindow`,默认 1000000)
    public init(contextWindow: Int = 1_000_000) {
        self.contextWindow = max(1, contextWindow)
    }

    // MARK: - 一轮

    /// 开一轮:用户这句上屏。主 Agent 是一本长期会话,不再插「新对话」分隔(ADR-0024 第 7 节修订 ADR-0021)。
    /// 事件开的一轮(Webhook、定时、任务结果):在用户消息的位置出一行来源标签,`text` 是标签标题。
    public func startTurn(_ text: String, source: Source) {
        add(source.isPerson ? .user(text, source) : .eventLabel(text, source))
        draftIndex = nil
        isRunning = true
    }

    /// 循环的播报:思考开新草稿位、文字增量写草稿、日志追加落成消息、读进的输入标已读。
    /// 替换条目、压缩记录与请求配置不进给人看的原样投影,所以不接那几种(ADR-0028:接谁不接谁由注册决定)
    public func handle(_ event: Thinking) {
        dropDraft()
    }

    public func handle(_ event: TextDelta) {
        if let index = draftIndex, case .assistant(let text) = messages[index].kind {
            messages[index].kind = .assistant(text + event.text)
        } else {
            add(.assistant(event.text))
            draftIndex = messages.count - 1
        }
    }

    public func handle(_ event: Appended) {
        if let item = event.entry.item { append(item) }
        // 标题栏用量(ADR-0026 第 3 节):每收到一条带用量的模型回复刷新
        if let usage = event.entry.usage { latestReplyUsage = usage }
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

    public func handle(_ event: InputRead) {
        if inputMessageIDs[event.message.id] != nil {
            markInputsRead([event.message.id])
        } else {
            append(.user(event.message.text))  // 不是从窗口进格的(没上过屏):照常上屏
        }
    }

    /// 压缩入账(替换条目、压缩记录)不进给人看的原样投影:给它也不显示。执行中、执行完、请求配置入账同理,没有入口
    public func handle(_ event: CompactionAppended) {}

    public func endTurn(_ outcome: JournalEntry.SessionEnd.Outcome, reason: String?) {
        switch outcome {
        case .denied: add(.notice("已取消" + (reason.map { ":\($0)" } ?? "")))
        case .failed: add(.notice("出错" + (reason.map { ":\($0)" } ?? "")))
        case .interrupted: add(.notice("已打断"))
        case .rewritten: add(.notice("已改写选中文字"))
        case .stepLimit: add(.notice("到步数上限了"))
        case .stuck: add(.notice("原地打转,先停下了"))
        case .truncated: add(.notice("输出被截断"))  // 已写的内容照常上屏,这里只出一行提示(ADR-0026 4.2)
        case .done, .empty: break
        }
        dropDraft()
        isRunning = false
    }

    /// 丢掉还没等到回复入账的草稿:那一半不入账(吐字后断流、重试或出错收尾,ADR-0026 4.1),不留成一条像是说完了的话。
    /// 被打断的半句先由循环入账、草稿随之落成消息(ADR-0026 4.3),到这里已经没有草稿,不受影响
    private func dropDraft() {
        if let index = draftIndex { messages.remove(at: index) }
        draftIndex = nil
    }

    // MARK: - 收件口(ADR-0024 4.4 / 4.7 第 2 条)

    /// 用户的话主 Agent 收下即上屏(运行中插队的、空闲时开头的这句都是),标「待处理」。
    public func addPendingInput(id: String, text: String, source: Source) {
        add(.user(text, source), mark: .pending)
        inputMessageIDs[id] = messages[messages.count - 1].id
    }

    /// 已在屏上的输入开新的一轮(开头的这句、排队格里取出的插话):只去掉标记,不再上屏一次。
    /// 返回屏上已经没有的输入 id:列表被清过(重新开始、切回旧对话),调用方照常上屏补一行
    @discardableResult
    public func startQueuedTurn(inputIDs: [String]) -> [String] {
        let lost = inputIDs.filter { inputMessageIDs[$0] == nil }
        markInputsRead(inputIDs)
        draftIndex = nil
        isRunning = true
        return lost
    }

    /// 没进主 Agent 就被丢弃的输入(上次进程留下的):人说的原话上屏、事件出来源标签,都标「未处理」。
    public func addDiscardedInput(text: String, source: Source) {
        add(source.isPerson ? .user(text, source) : .eventLabel(text, source), mark: .unprocessed)
    }

    /// 启动期入口攒着的话:先上屏标「待发送」,`id` 是入口自己的编号
    public func addUnsentInput(id: String, text: String, source: Source) {
        add(.user(text, source), mark: .unsent)
        unsentMessageIDs[id] = messages[messages.count - 1].id
    }

    /// 攒着的话没发出去(启动超时、事件日志没收下):「待发送」改标「未处理」;没有这条返回 false
    @discardableResult
    public func markUnsentUnprocessed(id: String) -> Bool {
        guard let messageID = unsentMessageIDs.removeValue(forKey: id),
              let index = messages.firstIndex(where: { $0.id == messageID }) else { return false }
        messages[index].mark = .unprocessed
        return true
    }

    /// 攒着的话发出去了:撤下「待发送」那条(主 Agent 收到后按插队或开轮重新上屏)
    public func removeUnsentInput(id: String) {
        guard let messageID = unsentMessageIDs.removeValue(forKey: id),
              let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        remove(at: index)
    }

    /// 被停止作废:标「未处理」。
    public func markInputsUnprocessed(_ ids: [String]) {
        setMark(.unprocessed, for: ids)
    }

    private func markInputsRead(_ ids: [String]) {
        setMark(nil, for: ids)
    }

    private func setMark(_ mark: InputMark?, for ids: [String]) {
        for id in ids {
            guard let messageID = inputMessageIDs[id],
                  let index = messages.firstIndex(where: { $0.id == messageID }) else { continue }
            messages[index].mark = mark
        }
    }

    /// 重新开始(ADR-0024 4.3 第 7 条):旧账归档,列表清空,只留一行提示。
    public func startOver() {
        messages = []
        inputMessageIDs = [:]
        draftIndex = nil
        latestReplyUsage = nil  // 另起一本账:标题栏那截等新账有了带用量的回复再显示
        add(.notice("已重新开始:旧的归档,照常保留 30 天"))
    }

    /// 外部提示行(如文字消息没发出去)。
    public func addNotice(_ text: String) {
        add(.notice(text))
    }

    // MARK: - 回读

    /// 启动回填最多上屏几条消息:长期会话的账很长,全上屏既慢又没人往回翻那么远;更早的在会话记录里
    public static let seedMessageLimit = 200

    /// 用会话日志填充(启动时回读整本长期会话的原样投影);`unread`:上次进了收件口却没读到的话,按来源显示、标「未处理」接在后面。
    /// 回填前已经上屏的(拼账还在后台时就来了的输入)排在回填的历史之后。
    public func seed(_ conversation: Conversation, unread: [JournalEntry.InboxNote] = []) {
        // 标题栏用量(ADR-0026 第 3 节):只取主 Agent 自己那本账上最近一条带用量的回复;没有就不显示那一截
        latestReplyUsage = conversation.entries.reversed().first { $0.usage != nil }?.usage
        var history = Projection(nextID: nextID)
        for item in conversation.items { history.apply(item) }
        if history.messages.count > Self.seedMessageLimit { history.messages.removeFirst(history.messages.count - Self.seedMessageLimit) }
        for note in unread {
            let label = EventInputLabel.parse(note.text)
            if let label, !label.source.isPerson {
                history.add(.eventLabel(label.title, label.source), mark: .unprocessed)
            } else {
                let body = label?.body ?? note.text
                history.add(.user(Self.said(in: body) ?? body, note.source.isPerson ? note.source : .text), mark: .unprocessed)
            }
        }
        draftIndex = nil
        nextID = history.nextID
        messages = history.messages + messages  // 一次赋值
    }

    /// 压缩点处的分隔行:`chat` 投影在每次压缩成功处加一行(ADR-0033 第 11.5 节);启动回填不显示分隔,切回旧对话才显示
    public nonisolated static let compactedDivider = "以上内容已压缩成摘要"

    /// 切回旧对话(/resume,ADR-0032):列表清空,整本历史上屏(原样投影,不设条数上限——压缩前的原话也在),
    /// 每次压缩成功处(被盖住的最后一条原话之后)加一行分隔,最后一行提示。拼好局部数组一次赋值
    public func showHistory(_ conversation: Conversation, notice: String) {
        latestReplyUsage = conversation.entries.reversed().first { $0.usage != nil }?.usage  // 切回的那本成了当前账
        var history = Projection(nextID: nextID)
        let dividers = Self.compactionDividers(conversation)
        for entry in conversation.entries {
            guard case .item(let item, .append) = entry.kind else { continue }
            history.apply(item)
            if dividers.contains(entry.seq) { history.add(.notice(Self.compactedDivider)) }
        }
        history.add(.notice(notice))
        inputMessageIDs = [:]
        draftIndex = nil
        nextID = history.nextID
        messages = history.messages
    }

    // MARK: - 私有

    /// 实时入账的一条:同回读的规则,作用在当前列表上(流式草稿就地替换)
    private func append(_ item: ConversationItem) {
        var live = Projection(messages: messages, nextID: nextID, draft: draftIndex)
        live.apply(item)
        nextID = live.nextID
        messages = live.messages
        draftIndex = live.draft
    }

    /// 「用户说:「…」」消息里的原话(可多行;去掉其后的「用户指了」段落);不是这种格式返回 nil。
    nonisolated static func said(in text: String) -> String? {
        let cut = ["\n用户指了", "\n" + MainAgentInput.skillHeader, "\n" + MainAgentInput.selectionHeader].compactMap { text.range(of: $0)?.lowerBound }.min()
        let body = cut.map { String(text[..<$0]) } ?? text
        let prefix = "用户说:「", suffix = "」"
        guard body.hasPrefix(prefix), body.hasSuffix(suffix), body.count >= prefix.count + suffix.count else { return nil }
        return String(body.dropFirst(prefix.count).dropLast(suffix.count))
    }

    private func add(_ kind: Kind, mark: InputMark? = nil) {
        messages.append(Message(id: nextID, kind: kind, mark: mark))
        nextID += 1
    }

    private func remove(at index: Int) {
        messages.remove(at: index)
        if let draft = draftIndex, draft > index { draftIndex = draft - 1 }
    }
}
