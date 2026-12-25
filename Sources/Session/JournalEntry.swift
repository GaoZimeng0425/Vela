import AgentCore
import Foundation
import Transcriber

/// 会话记录的一条(ADR-0020)。落盘时与公共字段平铺在同一个 JSON 对象里,`type` 区分种类。
public enum JournalEntry: Sendable, Equatable {
    case sessionStart(SessionStart)
    /// 用户这句话的终稿(听写与 Agent 都有)
    case utterance(Utterance)
    /// 这个文件接在哪个文件之后(主 Agent 长期会话的分段链,ADR-0024 4.8 第 8 条)
    case continuation(Continuation)
    /// 会话日志的一条,原样 + 计时
    case item(ItemRecord)
    case gate(GateDecision)
    /// 模型请求的一次重试(ADR-0026 4.1):第几次、等多久、为什么。重试不进账,只记在会话记录里
    case retry(Retry)
    /// 改写快路径(有选区先试原地改写)
    case rewrite(Rewrite)
    /// 听写终稿怎么输进去的
    case injection(Injection)
    /// 收件旁注(ADR-0024 4.4 第 9 条):输入进了收件口的哪一格;被读走时另记一条带同一 id 的 `item`。
    /// 有旁注、没有条目,就是还没读——重启后标「未处理」,不自动跑
    case inboxNote(InboxNote)
    /// 收件口里作废的输入(手动停止清空两格,ADR-0024 4.4 第 7 条):与旁注同 id,重启后算已处理、不标「未处理」
    case inboxDiscard(InboxDiscard)
    /// 账上不是会话条目的一条(ADR-0024 4.8 第 6、9 条):压缩开始 / 留底 / 压缩结束 / 请求配置,带账序号。
    /// 会话条目(含替换条目)走 `item`
    case ledgerRecord(LedgerEntry)
    /// 重新开始(ADR-0024 4.3 第 7 条):主 Agent 那一本账到此归档、另起一本;这个文件是新账的第一段,
    /// 重启拼账沿 continuation 往前读到这里为止
    case ledgerRestart(LedgerRestart)
    /// 切回旧对话(/resume):当前这本归档,接着旧的那本记;这个文件是切回后的第一段,沿 `resumed` 接到旧账最新一段。
    /// 文件名最新,重启拼账从它读起(不改旧文件的名字)
    case ledgerResume(LedgerResume)
    case sessionEnd(SessionEnd)

    var type: String {
        switch self {
        case .sessionStart: "session-start"
        case .utterance: "utterance"
        case .continuation: "continuation"
        case .item: "item"
        case .gate: "gate"
        case .retry: "retry"
        case .rewrite: "rewrite"
        case .injection: "injection"
        case .inboxNote: "inbox-note"
        case .inboxDiscard: "inbox-discard"
        case .ledgerRecord(let entry): Self.ledgerRecordType(entry.kind)
        case .ledgerRestart: "ledger-restart"
        case .ledgerResume: "ledger-resume"
        case .sessionEnd: "session-end"
        }
    }

    public struct SessionStart: Sendable, Equatable, Codable {
        public let kind: SessionKind
        /// 开场时的前台应用 bundle id
        public let frontApp: String?
        /// 决策模型名(Agent 才有)
        public let model: String?
        /// 输入方式:voice / text(对话窗口打字,ADR-0021);旧记录无此字段
        public let input: String?
        /// 干活 Agent 的一次运行(kind = task):任务号、触发它的事件序号、根事件序号、profile(ADR-0024 4.2 第 1 条)
        public let taskRun: TaskRunStart?

        public init(kind: SessionKind, frontApp: String? = nil, model: String? = nil, input: String? = nil,
                    taskRun: TaskRunStart? = nil) {
            self.kind = kind
            self.frontApp = frontApp
            self.model = model
            self.input = input
            self.taskRun = taskRun
        }
    }

    public struct LedgerRestart: Sendable, Equatable, Codable {
        /// 归档的旧账最新一段的会话 id(旧账从那里沿 continuation 往前;nil = 之前没有账)
        public let archived: String?

        public init(archived: String?) {
            self.archived = archived
        }
    }

    public struct LedgerResume: Sendable, Equatable, Codable {
        /// 切回的那本旧账最新一段的会话 id(拼账从这里沿 continuation 往前)
        public let resumed: String
        /// 切回时归档的当前这本最新一段的会话 id(nil = 当时没有账)
        public let archived: String?

        public init(resumed: String, archived: String?) {
            self.resumed = resumed
            self.archived = archived
        }
    }

    public struct Utterance: Sendable, Equatable, Codable {
        public let text: String
        /// true = 引擎定稿失败,终稿回落为未定稿文本
        public let degraded: Bool
        public let segments: [TranscriptSegment]?
        /// 按住时长(按下 → 松键)
        public let holdMs: Int?
        /// 松键 → 出终稿
        public let finalizeMs: Int?
        /// 原始录音文件名(相对本场目录,16-bit WAV;写入端存档后填)
        public var audio: String?

        public init(text: String, degraded: Bool, segments: [TranscriptSegment]? = nil, holdMs: Int? = nil,
                    finalizeMs: Int? = nil, audio: String? = nil) {
            self.text = text
            self.degraded = degraded
            self.segments = segments
            self.holdMs = holdMs
            self.finalizeMs = finalizeMs
            self.audio = audio
        }
    }

    /// 接上一段:这个记录文件接在哪个文件之后(主 Agent 那一本长期会话的分段链,ADR-0024 4.8 第 8 条)。
    public struct Continuation: Sendable, Equatable, Codable {
        /// 上一段的会话 id
        public let from: String
        /// 接上时账的原样投影有多少条(只作排查参考;压缩换段时记 0)
        public let ledgerItems: Int
        /// 同一次运行里压缩换的段(上一段与本段是同一次运行;重启算「未处理」时把这几段的旁注合在一起看)
        public let sameRun: Bool

        public init(from: String, ledgerItems: Int, sameRun: Bool = false) {
            self.from = from
            self.ledgerItems = ledgerItems
            self.sameRun = sameRun
        }

        private enum CodingKeys: String, CodingKey {
            case from, ledgerItems, sameRun
            /// 第 3 步之前的写法(那时叫「带进本场的上文条数」)
            case legacyItems = "seedItems"
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            from = try container.decode(String.self, forKey: .from)
            ledgerItems = try container.decodeIfPresent(Int.self, forKey: .ledgerItems)
                ?? container.decodeIfPresent(Int.self, forKey: .legacyItems) ?? 0
            sameRun = try container.decodeIfPresent(Bool.self, forKey: .sameRun) ?? false
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(from, forKey: .from)
            try container.encode(ledgerItems, forKey: .ledgerItems)
            if sameRun { try container.encode(true, forKey: .sameRun) }
        }
    }

    public struct Rewrite: Sendable, Equatable, Codable {
        public let selection: String
        public let instruction: String
        /// nil = 模型判定不是改写指令,转交 Agent
        public let output: String?
        public let ok: Bool?

        public init(selection: String, instruction: String, output: String?, ok: Bool?) {
            self.selection = selection
            self.instruction = instruction
            self.output = output
            self.ok = ok
        }
    }

    public struct Injection: Sendable, Equatable, Codable {
        /// ax / paste / keystroke / live(实时上屏已到位)/ secure(密码框跳过)/ failed
        public let route: String
        /// 全程实时上屏(false = 中途改为松手后一次输入)
        public let live: Bool
        public let ok: Bool

        public init(route: String, live: Bool, ok: Bool) {
            self.route = route
            self.live = live
            self.ok = ok
        }
    }

    public struct InboxDiscard: Sendable, Equatable, Codable {
        /// 作废的那条输入的事件 id(与它的旁注相同)
        public let id: String
        public init(id: String) { self.id = id }
    }

    public struct InboxNote: Sendable, Equatable, Codable {
        /// 事件 id(与被读走后那条 `item` 的 `inboxId` 相同;同一事件只记一条旁注)
        public let id: String
        public let slot: InboxSlot
        /// 入账时的原文(重启后据此显示「未处理」的那句话)
        public let text: String
        /// 从哪个入口来的(重启后按它显示);旧记录没有此字段,按打字算
        public let source: ChatFeed.Source

        public init(id: String, slot: InboxSlot, text: String, source: ChatFeed.Source = .text) {
            self.id = id
            self.slot = slot
            self.text = text
            self.source = source
        }

        private enum Keys: String, CodingKey { case id, slot, text, source }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            id = try c.decode(String.self, forKey: .id)
            slot = try c.decode(InboxSlot.self, forKey: .slot)
            text = try c.decode(String.self, forKey: .text)
            source = try c.decodeIfPresent(ChatFeed.Source.self, forKey: .source) ?? .text
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(id, forKey: .id)
            try c.encode(slot, forKey: .slot)
            try c.encode(text, forKey: .text)
            try c.encode(source, forKey: .source)
        }
    }

    /// 模型请求的一次重试(ADR-0026 4.1):第几次、等多久、为什么。不进账——账上只记完整的回复;
    /// 一次重试一行,等待的毫秒数含抖动(服务端要求等的时候是它给的数)
    public struct Retry: Sendable, Equatable, Codable {
        /// 这次请求是这一步的第几次尝试(第 n 次尝试失败后重试,attempt = n;每个请求各自计数)
        public let attempt: Int
        /// 重试前等多久(毫秒)
        public let waitMs: Int
        /// 为什么重试(错误分类的人话;服务端给了等待时间时说明「按服务端要求等」)
        public let reason: String

        public init(attempt: Int, waitMs: Int, reason: String) {
            self.attempt = attempt
            self.waitMs = waitMs
            self.reason = reason
        }
    }

    public struct SessionEnd: Sendable, Equatable, Codable {
        public enum Outcome: String, Sendable, Equatable, Codable {
            case done
            case stepLimit = "step-limit"
            /// 原地打转:连着几步调用都被拦下,提前收口
            case stuck
            case interrupted
            case denied
            case failed
            /// 输出被截断(ADR-0026 4.2):模型的回复到了输出上限,已写的内容照常入账;循环按「输出被截断」收尾时由运行器写(ADR-0026 第 15 节)
            case truncated
            /// 没听到内容
            case empty
            case rewritten
        }

        public let outcome: Outcome
        public let reason: String?
        /// 结束时的放行记忆(重启时恢复)
        public let grantedRules: [String]
        /// 开场 → 收尾
        public let totalMs: Int
        /// 干活 Agent 交付的结果(ADR-0024 4.2 第 2 条:任务档案可以从它补出来)
        public let taskRun: TaskRunEnd?

        public init(outcome: Outcome, reason: String? = nil, grantedRules: [String] = [], totalMs: Int,
                    taskRun: TaskRunEnd? = nil) {
            self.outcome = outcome
            self.reason = reason
            self.grantedRules = grantedRules
            self.totalMs = totalMs
            self.taskRun = taskRun
        }
    }
}

/// 会话日志条目的落盘形态:角色平铺(user / observation / assistant / tool-result),截图另存只记文件名。
public struct ItemRecord: Sendable, Equatable {
    /// 条目本身(观察的截图字节已剥离)
    public var item: ConversationItem
    /// 截图文件名(相对本场截图目录)
    public var image: String?
    /// 回复它的模型(assistant)
    public let model: String?
    /// 耗时:观察 = 采集;回复 = 请求到完整回复;工具结果 = 执行(未执行的为 nil)
    public let ms: Int?
    /// 回复的首字延迟
    public let firstTextMs: Int?
    /// 这条 user 条目从收件口读来:对应旁注的事件 id(ADR-0024 4.4 第 9 条);其余条目为 nil
    public let inboxId: String?
    /// 账序号(ADR-0024 4.8:重启按它原样重建,不重新编号);第 3 步之前的旧记录没有
    public var ledgerSeq: Int?
    /// 加入模型视图的标记;nil = append(旧记录一律是 append)
    public var mark: ModelViewMark?
    /// 模型回复的请求戳(ADR-0024 4.8 第 9 条)
    public var requestStamp: RequestStamp?
    /// 这条用户的话是哪个挂钩追加的(ADR-0028):给界面看,不给模型看;循环自己入账的为 nil,落盘时不写
    public var hook: String?
    /// 模型回复才有:接口回报的这次请求的用量(ADR-0026 第 3 节);旧记录、没回报的为 nil,落盘时不写
    public var usage: TokenUsage?
    /// 这条回复是被打断时已说出的那半句(ADR-0026 4.3);默认 false,落盘时不写
    public var interrupted: Bool

    public init(item: ConversationItem, image: String? = nil, model: String? = nil, ms: Int? = nil, firstTextMs: Int? = nil,
                inboxId: String? = nil, ledgerSeq: Int? = nil, mark: ModelViewMark? = nil, requestStamp: RequestStamp? = nil,
                hook: String? = nil, usage: TokenUsage? = nil, interrupted: Bool = false) {
        self.item = item
        self.image = image
        self.model = model
        self.ms = ms
        self.firstTextMs = firstTextMs
        self.inboxId = inboxId
        self.ledgerSeq = ledgerSeq
        self.mark = mark
        self.requestStamp = requestStamp
        self.hook = hook
        self.usage = usage
        self.interrupted = interrupted
    }

    /// 带账序号与标记的一条(账上的形态);旧记录(没有账序号)为 nil。
    public var ledgerEntry: LedgerEntry? {
        ledgerSeq.map {
            LedgerEntry(seq: $0, kind: .item(item, mark ?? .append), requestStamp: requestStamp, hook: hook,
                        usage: usage, interrupted: interrupted)
        }
    }
}

extension ItemRecord: Codable {
    private enum Keys: String, CodingKey {
        case role, text, calls, capturedAt, callId, name, ok, detail, effect, image, model, ms, firstTextMs, inboxId
        case ledgerSeq, mark, requestStamp, hook, usage, interrupted, reasoning
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .role) {
        case "user":
            item = .user(try c.decode(String.self, forKey: .text))
        case "observation":
            item = .observation(Observation(text: try c.decode(String.self, forKey: .text),
                                            capturedAt: try c.decodeIfPresent(TimeInterval.self, forKey: .capturedAt) ?? 0))
        case "assistant":
            item = .assistant(AssistantMessage(text: try c.decode(String.self, forKey: .text),
                                               calls: try c.decodeIfPresent([ToolCall].self, forKey: .calls) ?? [],
                                               reasoning: try c.decodeIfPresent(String.self, forKey: .reasoning)))
        case "tool-result":
            item = .toolResult(callID: try c.decode(String.self, forKey: .callId), name: try c.decode(String.self, forKey: .name),
                               result: ToolResult(ok: try c.decode(Bool.self, forKey: .ok), detail: try c.decode(String.self, forKey: .detail),
                                                  effect: try c.decodeIfPresent(ActionEffect.self, forKey: .effect)))
        case let role:
            throw DecodingError.dataCorruptedError(forKey: .role, in: c, debugDescription: "未知角色 \(role)")
        }
        image = try c.decodeIfPresent(String.self, forKey: .image)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        ms = try c.decodeIfPresent(Int.self, forKey: .ms)
        firstTextMs = try c.decodeIfPresent(Int.self, forKey: .firstTextMs)
        inboxId = try c.decodeIfPresent(String.self, forKey: .inboxId)
        ledgerSeq = try c.decodeIfPresent(Int.self, forKey: .ledgerSeq)
        mark = try c.decodeIfPresent(ModelViewMark.self, forKey: .mark)
        requestStamp = try c.decodeIfPresent(RequestStamp.self, forKey: .requestStamp)
        hook = try c.decodeIfPresent(String.self, forKey: .hook)
        usage = try c.decodeIfPresent(TokenUsage.self, forKey: .usage)
        interrupted = try c.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch item {
        case .user(let text), .userWithImages(let text, _):
            try c.encode("user", forKey: .role)
            try c.encode(text, forKey: .text)
        case .observation(let obs):
            try c.encode("observation", forKey: .role)
            try c.encode(obs.text, forKey: .text)
            try c.encode(obs.capturedAt, forKey: .capturedAt)
        case .assistant(let message):
            try c.encode("assistant", forKey: .role)
            try c.encode(message.text, forKey: .text)
            if !message.calls.isEmpty { try c.encode(message.calls, forKey: .calls) }
            // 思考原样落盘(ADR-0026 第 5 节):没开回传的回复没有,不写这一键
            if let reasoning = message.reasoning { try c.encode(reasoning, forKey: .reasoning) }
        case .toolResult(let callID, let name, let result):
            try c.encode("tool-result", forKey: .role)
            try c.encode(callID, forKey: .callId)
            try c.encode(name, forKey: .name)
            try c.encode(result.ok, forKey: .ok)
            try c.encode(result.detail, forKey: .detail)
            try c.encodeIfPresent(result.effect, forKey: .effect)
        }
        try c.encodeIfPresent(image, forKey: .image)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(ms, forKey: .ms)
        try c.encodeIfPresent(firstTextMs, forKey: .firstTextMs)
        try c.encodeIfPresent(inboxId, forKey: .inboxId)
        try c.encodeIfPresent(ledgerSeq, forKey: .ledgerSeq)
        if let mark, mark != .append { try c.encode(mark, forKey: .mark) }
        try c.encodeIfPresent(requestStamp, forKey: .requestStamp)
        try c.encodeIfPresent(hook, forKey: .hook)
        try c.encodeIfPresent(usage, forKey: .usage)
        if interrupted { try c.encode(true, forKey: .interrupted) }
    }
}

/// 一行在写入队列里的三个时刻(ADR-0020 第 1 条)。开轮排在会话记录开场的两行写完之后(ADR-0024 4.7 第 8 条),
/// 行写得慢,用户的话就上屏晚、回得晚;带上这三个时刻,事后看得出慢在哪一段。
public struct WriteTiming: Sendable, Equatable {
    /// 排进写入队列(编排层调记录端的那一刻)
    public let queued: Date
    /// 写入任务开始跑,从这一刻起等前一行。`queued` 到这里久 = 主线程没排上
    public let started: Date
    /// 前一行写完(第一行没有)。`started` 到这里久 = 前一行写得慢(前一行写完后这次恢复要回主线程再排一次队,也算在这一段里);
    /// 这里到行自己的 `timestamp` 久 = 写盘的执行器没空
    public let previousDone: Date?

    /// 从排进队列到开始写这一行超过这个数才算慢、才带这一份:平时在 0.01 秒以内
    /// (2026-12-17 量过 27 次打字开场的头两行,25 次在 0.01 秒以内,2 次约 21 秒)
    public static let slowAfter: TimeInterval = 0.1

    public init(queued: Date, started: Date, previousDone: Date?) {
        self.queued = queued
        self.started = started
        self.previousDone = previousDone
    }

    /// 按开始写这一行的时刻算,排队慢过了 `slowAfter`
    public func isSlow(writtenAt: Date) -> Bool {
        writtenAt.timeIntervalSince(queued) > Self.slowAfter
    }
}

extension WriteTiming: Codable {
    private enum Keys: String, CodingKey { case queued, started, previousDone }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let format = JournalLine.timeFormat
        queued = try format.parse(try c.decode(String.self, forKey: .queued))
        started = try format.parse(try c.decode(String.self, forKey: .started))
        previousDone = try c.decodeIfPresent(String.self, forKey: .previousDone).map { try format.parse($0) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        let format = JournalLine.timeFormat
        try c.encode(format.format(queued), forKey: .queued)
        try c.encode(format.format(started), forKey: .started)
        try c.encodeIfPresent(previousDone.map { format.format($0) }, forKey: .previousDone)
    }
}

/// 落盘的一行:公共字段 + 条目(平铺)。
public struct JournalLine: Sendable, Equatable {
    public let sessionId: String
    public let seq: Int
    public let timestamp: Date
    public let entry: JournalEntry
    /// 写入排队计时:只有排队慢的行才带(ADR-0020 第 1 条,2026-12-17 补);旧记录与平时的行没有
    public let timing: WriteTiming?
}

extension JournalLine: Codable {
    private enum Keys: String, CodingKey { case sessionId, seq, timestamp, type, timing }

    /// ISO-8601 带毫秒、UTC(与 Claude Code 会话记录同款)
    static let timeFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        seq = try c.decode(Int.self, forKey: .seq)
        timestamp = try Self.timeFormat.parse(try c.decode(String.self, forKey: .timestamp))
        // 计时只是事后查慢在哪用的:读不出就当没有,别让整行读不出(坏行会被跳过,账上少一行)
        timing = try? c.decode(WriteTiming.self, forKey: .timing)
        switch try c.decode(String.self, forKey: .type) {
        case "session-start": entry = .sessionStart(try .init(from: decoder))
        case "utterance": entry = .utterance(try .init(from: decoder))
        case "continuation": entry = .continuation(try .init(from: decoder))
        case "item": entry = .item(try .init(from: decoder))
        case "gate": entry = .gate(try .init(from: decoder))
        case "retry": entry = .retry(try .init(from: decoder))
        case "rewrite": entry = .rewrite(try .init(from: decoder))
        case "injection": entry = .injection(try .init(from: decoder))
        case "inbox-note": entry = .inboxNote(try .init(from: decoder))
        case "inbox-discard": entry = .inboxDiscard(try .init(from: decoder))
        case "session-end": entry = .sessionEnd(try .init(from: decoder))
        case "ledger-restart": entry = .ledgerRestart(try .init(from: decoder))
        case "ledger-resume": entry = .ledgerResume(try .init(from: decoder))
        case let type where JournalEntry.ledgerRecordTypes.contains(type):
            entry = .ledgerRecord(try JournalEntry.decodeLedgerRecord(type: type, from: decoder))
        case let type: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "未知类型 \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(seq, forKey: .seq)
        try c.encode(Self.timeFormat.format(timestamp), forKey: .timestamp)
        try c.encode(entry.type, forKey: .type)
        try c.encodeIfPresent(timing, forKey: .timing)
        switch entry { // 条目字段写进同一个对象(平铺)
        case .sessionStart(let p): try p.encode(to: encoder)
        case .utterance(let p): try p.encode(to: encoder)
        case .continuation(let p): try p.encode(to: encoder)
        case .item(let p): try p.encode(to: encoder)
        case .gate(let p): try p.encode(to: encoder)
        case .retry(let p): try p.encode(to: encoder)
        case .rewrite(let p): try p.encode(to: encoder)
        case .injection(let p): try p.encode(to: encoder)
        case .inboxNote(let p): try p.encode(to: encoder)
        case .inboxDiscard(let p): try p.encode(to: encoder)
        case .ledgerRecord(let p): try JournalEntry.encodeLedgerRecord(p, to: encoder)
        case .ledgerRestart(let p): try p.encode(to: encoder)
        case .ledgerResume(let p): try p.encode(to: encoder)
        case .sessionEnd(let p): try p.encode(to: encoder)
        }
    }
}
