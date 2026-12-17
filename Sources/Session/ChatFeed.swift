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

    public enum ToolStatus: Sendable, Equatable {
        case running
        case ok(String)
        case failed(String)
    }

    public enum Kind: Sendable, Equatable {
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

    /// 插队标记(ADR-0024 4.7 第 2 条):插队的话发出即上屏标「待处理」,被读走后去掉;
    /// 被停止作废、或崩溃前没读到的标「未处理」(不会自动再跑,要用户重说)。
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

    private var nextID = 0
    /// 收件口里还没读的用户话:事件 id → 消息 id
    private var inputMessageIDs: [String: Int] = [:]
    /// 启动期入口攒着的话:入口编号 → 消息 id
    private var unsentMessageIDs: [String: Int] = [:]
    /// 本步流式回复草稿所在的位置(收到完整回复时替换)
    private var draftIndex: Int? {
        didSet { draftID = draftIndex.map { messages[$0].id } }
    }

    public init() {}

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
        draftIndex = nil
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
        draftIndex = nil
        isRunning = false
    }

    // MARK: - 收件口(ADR-0024 4.4 / 4.7 第 2 条)

    /// 插队的话发出即上屏,标「待处理」。
    public func addPendingInput(id: String, text: String, source: Source) {
        add(.user(text, source), mark: .pending)
        inputMessageIDs[id] = messages[messages.count - 1].id
    }

    /// 排队格里的输入开新的一轮:它已在屏上,只去掉标记,不再上屏一次。
    public func startQueuedTurn(inputIDs: [String]) {
        markInputsRead(inputIDs)
        draftIndex = nil
        isRunning = true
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
            guard let messageID = inputMessageIDs.removeValue(forKey: id),
                  let index = messages.firstIndex(where: { $0.id == messageID }) else { continue }
            messages[index].mark = mark
        }
    }

    /// 重新开始(ADR-0024 4.3 第 7 条):旧账归档,列表清空,只留一行提示。
    public func startOver() {
        messages = []
        inputMessageIDs = [:]
        draftIndex = nil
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
        let earlier = messages
        messages = []
        draftIndex = nil
        for item in conversation.items { append(item) }
        if messages.count > Self.seedMessageLimit { messages.removeFirst(messages.count - Self.seedMessageLimit) }
        for note in unread {
            let label = EventInputLabel.parse(note.text)
            if let label, !label.source.isPerson {
                add(.eventLabel(label.title, label.source), mark: .unprocessed)
            } else {
                let body = label?.body ?? note.text
                add(.user(Self.said(in: body) ?? body, note.source.isPerson ? note.source : .text), mark: .unprocessed)
            }
        }
        messages += earlier
        draftIndex = nil
    }

    /// 压缩点处的分隔行(切回旧对话回填完整历史时)
    public static let compactedDivider = "以上内容已压缩成摘要"

    /// 切回旧对话(/resume,ADR-0032):列表清空,整本历史上屏(原样投影,不设条数上限——压缩前的原话也在),
    /// 每次压缩成功处(被盖住的最后一条原话之后)加一行分隔,最后一行提示
    public func showHistory(_ conversation: Conversation, notice: String) {
        messages = []
        inputMessageIDs = [:]
        draftIndex = nil
        let dividers = Self.compactionDividers(conversation)
        for entry in conversation.entries {
            guard case .item(let item, .append) = entry.kind else { continue }
            append(item)
            if dividers.contains(entry.seq) { add(.notice(Self.compactedDivider)) }
        }
        draftIndex = nil
        add(.notice(notice))
    }

    /// 每次压缩成功盖住的最后一条原话(append 起源)的账序号
    static func compactionDividers(_ conversation: Conversation) -> Set<Int> {
        let appended = Set(conversation.entries.compactMap { entry -> Int? in
            if case .item(_, .append) = entry.kind { entry.seq } else { nil }
        })
        return Set(conversation.entries.compactMap { entry -> Int? in
            guard case .compactionSummary(let summary) = entry.kind else { return nil }
            return summary.covered.filter(appended.contains).max()
        })
    }

    // MARK: - 私有

    private func append(_ item: ConversationItem) {
        switch item {
        case .user(let text):
            if let said = Self.said(in: text) {
                add(.user(said, .voice))
            } else if let label = EventInputLabel.parse(text) {
                if label.source.isPerson {
                    add(.user(Self.said(in: label.body) ?? label.body, label.source))
                } else {
                    add(.eventLabel(label.title, label.source))
                }
            } else {
                add(.notice(text.trimmingCharacters(in: CharacterSet(charactersIn: "〔〕"))))
            }
        case .observation:
            break
        case .assistant(let message):
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = draftIndex {
                if text.isEmpty { remove(at: index) } else { messages[index].kind = .assistant(text) }
            } else if !text.isEmpty {
                add(.assistant(text))
            }
            draftIndex = nil
            for call in message.calls {
                add(.tool(callID: call.id, name: call.name, summary: call.argumentSummary, status: .running))
            }
        case .toolResult(let callID, let name, let result):
            if name == TaskDispatchReceipt.toolName, placeTaskCard(callID: callID, result: result) { return }
            guard let index = messages.lastIndex(where: {
                if case .tool(let id, _, _, _) = $0.kind { return id == callID } else { return false }
            }), case .tool(let id, let name, let summary, _) = messages[index].kind else { return }
            messages[index].kind = .tool(callID: id, name: name, summary: summary,
                                         status: result.ok ? .ok(result.detail) : .failed(result.detail))
        }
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
