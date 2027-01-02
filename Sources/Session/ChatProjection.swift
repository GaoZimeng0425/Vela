import AgentCore
import Foundation
import SessionCore

// 消息列表投影:Vela 自有,DSH 没有对应物。切换前对话窗口的消息列表由运行器与循环的播报一条条往 `ChatFeed` 里推
// (ADR-0021);切换后运行器不再推,列表从会话日志折出来(ADR-0033 第 11.5 节):收件口的改动管用户话的行与标记,
// 消息事件管行的内容。运行时增量折;重启与切回走投影缓存整表回填,晚订阅的靠日志回放补齐。
//
// 折的规矩与切换前回读用的那一条相同:用户的话按写法分成用户行、事件来源标签行或提示行;观察不出行;回复出了文字才有行,
// 每个调用一行(执行中);工具结果更新那一行,派活的回执换成任务卡;每次压缩成功处加一行分隔。替换进来的(瘦身短版、
// 压缩的检查点)不出行,列表里照旧留着原话。取消、出错、打断那些提示行是运行器的界面态,不进日志,照旧由运行器给。
//
// 工具行的一句话是「这一步的说明」(`ToolActivity.detail`:先抹密钥、再并成一行截短),不是参数值拼起来的一串。
//
// 没跑就被拦下的调用,结果以「未执行」开头:循环拦的自己这么写,挂钩拦的、放行规则拒的在这里补上,界面靠它与失败分开。
//
// 键名 "chat",stateVersion 9(2027-01-02 只读了插件、Webhook 的轮回「不用说」的记号不出行;8 是2026-12-31 工具行带上卡,ADR-0069;同日一轮的合计多记最后一次调用的输入;2026-12-30 行记下打断与工具行的耗时、
// 一轮的合计挂到最后一条回复行上,ADR-0059 第二批;
// 2026-12-23 工具行的一句话换了取法,2026-12-24 被拦下的结果补「未执行」、行记下时刻;旧缓存作废、从日志重折)。
// 带视图(进投影缓存与变更通知),不进摘要(ADR-0033 第 11.9 节)。

/// 消息列表里的一行
public struct ChatRow: Sendable, Equatable, Codable {
    /// 行号,一场会话里递增;界面拿它当消息 id
    public var id: Int
    public var kind: ChatFeed.Kind
    /// 从收件口来的用户话:收件口里那条的事件 id
    public var inputID: String?
    /// 这一行来自哪条事件
    public var seq: Int?
    /// 那条事件的时刻(Unix 毫秒):用户的话是收下时,回复是写完时;读不到为 nil
    public var time: Int64?
    /// 用户的话带的附件。可选类型:旧缓存行没有这个键,默认空数组的话会解不开
    public var attachments: [ChatAttachment]?
    /// 被打断的半句回复(ADR-0059 第二批):日志里标了 `interrupted` 的那条;整句的为 nil
    public var interrupted: Bool?
    /// 工具行:这次调用从下达到结果落地用了几毫秒(ADR-0059 第二批);还在跑、读不到时刻的为 nil
    public var durationMs: Int64?
    /// 一轮的合计,只挂在这一轮最后一条回复行上(关轮时挂,ADR-0059 第二批)
    public var turn: TurnSummary?
    /// 工具行:结果带的卡(ADR-0069);没带的为 nil
    public var card: ToolCard?

    public init(id: Int, kind: ChatFeed.Kind, inputID: String? = nil, seq: Int? = nil, time: Int64? = nil,
                attachments: [ChatAttachment]? = nil) {
        self.id = id
        self.kind = kind
        self.inputID = inputID
        self.seq = seq
        self.time = time
        self.attachments = attachments
    }
}

/// 一轮的合计(ADR-0059 第二批):关轮时挂到这一轮最后一条回复行上,回复旁边那粒用量与点开的明细读它
public struct TurnSummary: Sendable, Equatable, Codable {
    /// 几次模型调用加起来的用量;有一次没回报就是 nil(合计会少算,少算的数不如不给)
    public var usage: AgentCore.TokenUsage?
    /// 最后一次调用的输入:每次调用都把整段对话重发一遍,所以占了多少上下文只看它,不看合计;那次没回报是 nil
    public var contextInput: Int?
    /// 模型调用了几次(出了消息的与没出的都算)
    public var calls: Int
    /// 其中没产出消息的尝试(失败后重试的那些)
    public var retries: Int
    /// 开轮到关轮的毫秒数;读不到时刻为 nil
    public var durationMs: Int64?
    /// 最后一条回复是哪个模型、哪一档思考强度写的;日志里没写的是 nil
    public var model: String?
    public var effort: String?
}

/// 开着的那一轮的账(ADR-0059 第二批):每条回复落地时往里累,关轮时结成 `TurnSummary` 挂到回复行上
struct ChatOpenTurn: Sendable, Equatable, Codable {
    /// 开轮的时刻(Unix 毫秒);读不到为 nil
    var startedAt: Int64?
    /// 几次调用加起来的用量(有数的相加,不拿一份「0 用量」当底:它的缓存、思考两项是空的,一加就把真数据抹掉);
    /// `unreported` 记有几条回复没带用量
    var usage: AgentCore.TokenUsage?
    var unreported = 0
    /// 最后一次调用的输入;那次没回报是 nil
    var contextInput: Int?
    var calls = 0
    var retries = 0
    var model: String?
    var effort: String?
    /// 这一轮最后一条回复行的行号,关轮时挂到它上面;这一轮还没出过回复为 nil
    var lastReplyRowID: Int?
    /// 这一轮读过的是不是全是可以不回的事(`SilentReply`);还没读过为 nil
    var maySkipReply: Bool?

    /// 一条回复落地
    mutating func record(usage: AgentCore.TokenUsage?, model: String, effort: String?, replyRowID: Int?) {
        calls += 1
        if let usage { self.usage = self.usage.map { $0 + usage } ?? usage } else { unreported += 1 }
        contextInput = usage?.input
        self.model = model
        self.effort = effort
        if let replyRowID { lastReplyRowID = replyRowID }
    }

    /// 关轮时结账
    func summary(endedAt: Int64?) -> TurnSummary {
        TurnSummary(usage: unreported == 0 ? usage : nil, contextInput: contextInput, calls: calls, retries: retries,
                    durationMs: Self.duration(from: startedAt, to: endedAt), model: model, effort: effort)
    }

    /// 开轮到关轮的毫秒数:两头都有时刻才是数;关轮比开轮还早(时钟改过)不要负数
    static func duration(from startedAt: Int64?, to endedAt: Int64?) -> Int64? {
        guard let startedAt, let endedAt, endedAt >= startedAt else { return nil }
        return endedAt - startedAt
    }
}

extension AgentCore.TokenUsage {
    /// 两次调用相加:哪一项接口没回报(nil),加完还是 nil
    static func + (lhs: AgentCore.TokenUsage, rhs: AgentCore.TokenUsage) -> AgentCore.TokenUsage {
        AgentCore.TokenUsage(input: lhs.input + rhs.input, output: lhs.output + rhs.output,
                             cachedInput: lhs.cachedInput.flatMap { left in rhs.cachedInput.map { left + $0 } },
                             reasoningOutput: lhs.reasoningOutput.flatMap { left in rhs.reasoningOutput.map { left + $0 } },
                             total: lhs.total + rhs.total)
    }
}

public struct ChatState: Sendable, Equatable, Codable {
    public var rows: [ChatRow] = []
    public var nextID = 0
    /// 收件口里那条的事件 id → 行号
    var inputRow: [String: Int] = [:]
    /// 已入账的用户话:读走之后循环记了 `user/message`,「待处理」的标记据此摘掉
    var recordedInputs: Set<String> = []
    /// 调用 id → 工具行的行号
    var toolRow: [String: Int] = [:]
    /// 放行规则当场拒掉的调用
    var rejectedCalls: Set<String> = []
    /// 面上节点的事件序号 → 行号(压缩的分隔行要插在被盖住的最后一条原话之后)
    var rowOfSeq: [Int: Int] = [:]
    /// 最近一条带用量的回复的用量(ADR-0026 第 3 节,标题栏那一截的数据)。一轮开没开不在这里:轮界投影有
    public var latestUsage: AgentCore.TokenUsage?
    /// 开着的那一轮:每条回复落地时往里累,关轮时结成 `TurnSummary` 挂到回复行上(ADR-0059 第二批)
    var openTurn: ChatOpenTurn?
    /// 最近一次请求的思考强度:`request/header` 只在头变了时记一条,所以留在这,回复落地时取
    var latestEffort: String?

    public init(nextID: Int = 0) {
        self.nextID = nextID
    }
}

/// `chat` 投影的视图:行、最近一条用量,与已入账的输入。「已入账」不改行,但列表靠它摘掉「待处理」的标记——
/// 不进视图的话登记处不会为它发变更通知,读走进账的那句要等下一条行落地才去掉标记(ADR-0033 5.6 节「开轮去标记」)
public struct ChatView: Sendable, Equatable, Codable {
    public var rows: [ChatRow]
    public var latestUsage: AgentCore.TokenUsage?
    public var recordedInputs: Set<String>

    public init(rows: [ChatRow], latestUsage: AgentCore.TokenUsage?, recordedInputs: Set<String> = []) {
        self.rows = rows
        self.latestUsage = latestUsage
        self.recordedInputs = recordedInputs
    }

    private enum CodingKeys: String, CodingKey {
        case rows, latestUsage, recordedInputs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rows = try container.decode([ChatRow].self, forKey: .rows)
        latestUsage = try container.decodeIfPresent(AgentCore.TokenUsage.self, forKey: .latestUsage)
        // 没有这一项的旧缓存文档照常读得出来(当没有已入账的输入)
        recordedInputs = try container.decodeIfPresent(Set<String>.self, forKey: .recordedInputs) ?? []
    }
}

/// `chat` 投影:把消息事件与收件口的改动折成消息列表的行
public struct ChatProjection: SessionProjectionWiring {
    public static let key = "chat"
    public static let stateVersion = 9
    /// 插件动作「做成了」那一条话的开头(Vela 的 `PluginOutcome` 照它写)
    public static let pluginResultPrefix = "〔插件结果〕"
    /// 给 agent 的插件清单的开头(Vela 的 `PluginRoster` 照它写);列表里不出行
    public static let pluginRosterPrefix = "〔插件清单〕"
    /// 消息列表不进会话摘要
    public static let summary = false
    public typealias State = ChatState
    public typealias View = ChatView

    /// 抹密钥:内存里的日志是原文,工具行上屏、发手机之前先抹
    private let redact: @Sendable (String) -> String

    public init(redact: @escaping @Sendable (String) -> String = { $0 }) {
        self.redact = redact
    }

    public static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> ChatState {
        ChatState()
    }

    /// 折算:收下(`agent/inbox/spliced` 带插入的)出用户话的行;`user/message` 记下已入账;`assistant/message` 出回复行与
    /// 调用行、刷新用量、往开着的账里累;`tool/result` 更新调用行或换成任务卡、记下耗时;`compaction/summary` 出分隔行;
    /// `turn/start|end` 开账、结账(一轮的合计挂到最后一条回复行上,ADR-0059 第二批),`assistant/attempt` 记重试,
    /// `request/header` 记思考强度。别的事件原样返回传入的状态。
    public func apply(_ state: ChatState, event: SessionEvent) throws -> ChatState {
        switch event.data {
        case .turnStart:
            // 新的一轮开账(上一轮没关就崩了的,账丢在这里:它的合计没处挂)
            var next = state
            next.openTurn = ChatOpenTurn(startedAt: event.time > 0 ? event.time : nil)
            return next
        case .turnEnd:
            // 合计挂到这一轮最后一条回复行上;这一轮没出过回复(被拦、出错、只派了活)没处挂,只收账
            guard let open = state.openTurn else { return state }
            var next = state
            next.openTurn = nil
            guard let row = open.lastReplyRowID, let index = next.rows.firstIndex(where: { $0.id == row }) else { return next }
            next.rows[index].turn = open.summary(endedAt: event.time > 0 ? event.time : nil)
            return next
        case .requestHeader(let data):
            // 思考强度跟着头走;头只在变了时记一条,所以留在这,回复落地时取
            guard data.header.config.reasoningEffort != state.latestEffort else { return state }
            var next = state
            next.latestEffort = data.header.config.reasoningEffort
            return next
        case .assistantAttempt:
            // 没产出消息的一次尝试(失败后重试):记一笔
            guard state.openTurn != nil else { return state }
            var next = state
            next.openTurn?.retries += 1
            return next
        case .agentInboxSpliced(let splice):
            guard !splice.inserted.isEmpty else { return state }
            var next = state
            for message in splice.inserted where next.inputRow[message.id] == nil {
                next.append(Self.kind(for: SessionRequestAssembly.text(of: message.content)), inputID: message.id, from: event,
                            attachments: Self.attachments(of: message.content))
            }
            return next
        case .userMessage(let message):
            guard let row = state.inputRow[message.id] else {
                // 不是从收件口来的:观察不成行;挂钩追加的话追加进来的照写法出行;替换进来的(压缩的检查点)不出行
                guard event.surfaceOp == .append, PluginRosterNote.text(of: message) == nil else { return state }
                if case .runtimeContext = message.source { return state }
                var next = state
                next.append(Self.kind(for: SessionRequestAssembly.text(of: message.content)), from: event)
                return next
            }
            // 读走之后入账的那句:行在收下时已经出了,这里只记下「已入账」
            var next = state
            next.recordedInputs.insert(message.id)
            next.rowOfSeq[event.seq.value] = row
            if !message.id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) {
                let soFar = next.openTurn?.maySkipReply
                let text = SessionRequestAssembly.text(of: message.content)
                next.openTurn?.maySkipReply = SilentReply.allowed(soFar, reading: text)
            }
            return next
        case .toolResult(let data):
            // 瘦身的短版是替换进来的:列表里照旧留原文
            let callID = data.message.toolCallId
            let result = ToolResult(recorded: data)
            if event.surfaceOp == .append {
                var next = state
                return next.settle(result, callID: callID, endedAt: event.time > 0 ? event.time : nil) ? next : state
            }
            // 替换进来的那一行还是同一个调用:以后压缩盖到短版时,分隔行仍落在这一行之后
            guard event.surfaceOp != nil, event.surfaceOp != .append, let row = state.toolRowIndex(callID) else { return state }
            var next = state
            next.rowOfSeq[event.seq.value] = row
            return next
        case .assistantMessage(let data):
            var next = state
            let reply = SessionRequestAssembly.reply(from: data.message.content)
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var replyRowID: Int?
            let skipped = state.openTurn?.maySkipReply == true && SilentReply.isMarker(text)
            if !text.isEmpty, !skipped {
                replyRowID = next.append(.assistant(text), from: event)
                if data.interrupted == true { next.rows[next.rows.count - 1].interrupted = true } // 被打断的半句
            }
            for call in reply.calls {
                let detail = ToolActivity.line(redact(ToolActivity.detail(of: call)))
                next.append(.tool(callID: call.id, name: ToolActivity.name(of: call), summary: detail, status: .running), from: event)
                next.toolRow[call.id] = next.rows[next.rows.count - 1].id
            }
            if let usage = data.usage { next.latestUsage = SessionRequestAssembly.usage(usage) }
            // 这一轮的账:用量、模型、思考强度累进去,记下最后一条回复行
            next.openTurn?.record(usage: data.usage.map { SessionRequestAssembly.usage($0) }, model: data.message.source.model,
                                  effort: next.latestEffort, replyRowID: replyRowID)
            return next
        case .compactionSummary(let data):
            // 分隔行加在被盖住的最后一条出了行的原话之后;被盖的都没有出行(只有系统提示词、观察)就不出
            guard let last = data.shadowedSeqs.compactMap({ state.rowOfSeq[$0.value] }).max() else { return state }
            var next = state
            next.rows.insert(ChatRow(id: next.nextID, kind: .notice(ChatFeed.compactedDivider)),
                             at: next.position(afterRow: last))
            next.nextID += 1
            return next
        case .plugin:
            guard let callID = GateRecording.rejectedCall(in: event.data) else { return state }
            var next = state
            next.rejectedCalls.insert(callID)
            return next
        default:
            return state
        }
    }

    public func view(_ state: ChatState) -> ChatView {
        ChatView(rows: state.rows, latestUsage: state.latestUsage, recordedInputs: state.recordedInputs)
    }

    private static func attachments(of content: [ContentBlock]) -> [ChatAttachment]? {
        let found = content.compactMap(ChatAttachment.init)
        return found.isEmpty ? nil : found
    }

    /// 一句用户的话在列表里是哪一种行:「用户说:「…」」是用户行;带事件来源标签的,人说的还是用户行,其余出来源标签行;
    /// 别的(挂钩追加的话)去掉〔〕当提示行
    static func kind(for text: String) -> ChatFeed.Kind {
        // 插件动作做成了的那一条:只显示头一行,下面是给模型看的资料
        if text.hasPrefix(pluginResultPrefix) {
            return .notice(String(text.dropFirst(pluginResultPrefix.count).prefix { !$0.isNewline }))
        }
        if let said = ChatFeed.said(in: text) {
            return .user(said, .voice)
        }
        if let label = EventInputLabel.parse(text) {
            return label.source.isPerson ? .user(ChatFeed.said(in: label.body) ?? label.body, label.source)
                : .eventLabel(label.title, label.source)
        }
        return .notice(text.trimmingCharacters(in: CharacterSet(charactersIn: "〔〕")))
    }
}

extension ChatState {
    /// 某一行后面一行的位置;那一行已经不在(被盖掉又清了)就接在末尾
    func position(afterRow id: Int) -> Int {
        rows.firstIndex { $0.id == id }.map { $0 + 1 } ?? rows.count
    }

    /// 接在末尾,记下它来自哪条事件、那条事件的时刻(不是正数的当读不到,不记);返回行号
    @discardableResult
    mutating func append(_ kind: ChatFeed.Kind, inputID: String? = nil, from event: SessionEvent,
                         attachments: [ChatAttachment]? = nil) -> Int {
        let row = ChatRow(id: nextID, kind: kind, inputID: inputID, seq: event.seq.value, time: event.time > 0 ? event.time : nil,
                          attachments: attachments)
        nextID += 1
        rows.append(row)
        if let inputID { inputRow[inputID] = row.id }
        rowOfSeq[event.seq.value] = row.id
        return row.id
    }

    /// 工具结果落到这次调用的那一行:派活的回执换成任务卡,其余按成败落、记下耗时。调用不在这份列表上返回 false
    @discardableResult
    mutating func settle(_ result: ToolResult, callID: String, endedAt: Int64? = nil) -> Bool {
        guard let index = toolRowIndex(callID) else { return false }
        if result.ok, let taskID = TaskDispatchReceipt.taskID(in: result.detail),
           case .tool(_, TaskDispatchReceipt.toolName, _, _) = rows[index].kind {
            rows[index].kind = .task(taskID: taskID)
        } else {
            setToolResult(result, callID: callID, at: index)
            rows[index].durationMs = ChatOpenTurn.duration(from: rows[index].time, to: endedAt)
            rows[index].card = result.card
        }
        return true
    }

    /// 一次调用的工具行;调用 id 重名时是最后那一行(与切换前回读的找法相同)
    func toolRowIndex(_ callID: String) -> Int? {
        if let row = toolRow[callID], let index = rows.firstIndex(where: { $0.id == row }),
           case .tool(let id, _, _, _) = rows[index].kind, id == callID { return index }
        return rows.lastIndex { if case .tool(let id, _, _, _) = $0.kind { id == callID } else { false } }
    }

    /// 工具结果落到那一行上
    mutating func setToolResult(_ result: ToolResult, callID: String, at index: Int) {
        guard case .tool(_, let name, let summary, _) = rows[index].kind else { return }
        rows[index].kind = .tool(callID: callID, name: name, summary: summary,
                                 status: result.ok ? .ok(result.detail) : .failed(reason(of: result, callID: callID)))
    }

    /// 没成的原因:没跑就被拦下的以「未执行」开头
    private func reason(of result: ToolResult, callID: String) -> String {
        // 回喂给模型的那几句里有给它的交代,行上换成说给用户的一句
        if result.detail == ToolResult.questionWithdrawn.detail {
            return "\(ToolActivity.refused):你说了新的话,这个问题没有问出来"
        }
        if result.isWithdrawn {
            return "\(ToolActivity.refused):你说了新的话,这个动作没有执行"
        }
        if result.effect == .refused, result.detail == ToolResult.afterWithdrawal.detail {
            return "\(ToolActivity.refused):你说了新的话,这一条没有执行"
        }
        let blocked = result.effect == .refused || rejectedCalls.contains(callID)
        guard blocked, ToolActivity.phase(ok: false, note: result.detail) != .refused else { return result.detail }
        return "\(ToolActivity.refused):\(result.detail)"
    }
}
