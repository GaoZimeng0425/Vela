import Foundation
import SessionCore

// 给模型的历史从事件日志里来(ADR-0033 第 11.3 节「账退役之后给模型的历史」):`deriveMessages()` 沿 surface
// 折出消息,这里把它映射进 provider 层认识的 `ModelRequest`——provider 层零改动。
// 同时是日志里的中立形态与 provider 层中立形态之间的换算表:回复的内容块、工具声明的 schema、用量。

// MARK: - 截图字节的存取处

/// 截图字节的存取处(ADR-0033 第 11.3 节「截图字节不进日志」):观察带图时字节存成文件,日志的消息里只记
/// 文件名;拼请求时按名字取回。`put` 在追加事件之前调,不占日志的锁。
public protocol SessionImageStoring: Sendable {
    /// 存一份 JPEG,返回日志里记的名字。
    func put(_ jpeg: Data, session: SessionId, seq: Int) throws -> String
    /// 按调用方给的名字存一份(用户附的图);存不下就抛,绝不假装存了。
    func put(_ jpeg: Data, session: SessionId, name: String) throws
    /// 按名字取回;没有为 nil。
    func get(_ name: String, session: SessionId) -> Data?
}

/// 不存图:名字照记,取不回。请求里就不带图。
public struct NoSessionImages: SessionImageStoring {
    public init() {}
    public func put(_ jpeg: Data, session: SessionId, seq: Int) throws -> String { "tool-\(seq).jpg" }
    public func put(_ jpeg: Data, session: SessionId, name: String) throws { throw SessionImagesUnavailable() }
    public func get(_ name: String, session: SessionId) -> Data? { nil }
}

/// 存在内存里(测试、单独跑循环用)。
public final class InMemorySessionImages: SessionImageStoring, @unchecked Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var files: [String: Data] = [:]

    public init() {}
    public func put(_ jpeg: Data, session: SessionId, seq: Int) throws -> String {
        let name = "tool-\(seq).jpg"
        lock.withLock { files[session + "/" + name] = jpeg }
        return name
    }

    public func put(_ jpeg: Data, session: SessionId, name: String) throws {
        lock.withLock { files[session + "/" + name] = jpeg }
    }

    public func get(_ name: String, session: SessionId) -> Data? {
        lock.withLock { files[session + "/" + name] }
    }
}

/// 这里存不了图(不落盘,或目录建不出来)。
public struct SessionImagesUnavailable: Error {
    public init() {}
}

// MARK: - 派生历史

/// 一场会话给模型看的历史(按 surface 顺序),连同拼请求要用的几样。
/// 观察只带最新一份(ADR-0033 第 1 节第 9 条):surface 上每一份观察都是一条消息(照 DSH 记运行时上下文的做法,
/// 每份都追加、都在面上),这里只取最后那一条,位置照旧在它入账的地方——与旧账模型投影里的观察规则同一条。
public struct SessionHistory: Sendable, Equatable {
    /// 面上开头那条 system 消息的正文,发请求用的就是它;之后追加的更新在 `items` 里(ADR-0026 第 22 节)。还没有为 nil。
    public let system: String?
    /// 历史条目,与 `seqs` 同序:各自是哪一条事件(surface 上的节点)。
    public let items: [ConversationItem]
    public let seqs: [SessionSeq]
    /// 日志里最近的一条观察(给模型看的历史里带着的就是它;后来被压缩盖掉时它仍在日志里,这里照样给);没有为 nil。
    /// 只用来估新观察的余量,不带图。
    public let latestObservation: Observation?
    /// 日志里已经出现过的调用 id(模型给了重复的,循环要改写)。
    public let usedCallIDs: Set<String>

    /// 空历史:日志折不出来时的兜底,按「什么都没有」记。
    public static let empty = SessionHistory(system: nil, items: [], seqs: [], latestObservation: nil, usedCallIDs: [])

    public init(system: String?, items: [ConversationItem], seqs: [SessionSeq], latestObservation: Observation?,
                usedCallIDs: Set<String>) {
        self.system = system
        self.items = items
        self.seqs = seqs
        self.latestObservation = latestObservation
        self.usedCallIDs = usedCallIDs
    }
}

/// 循环往日志里写的 Vela 自有记录的类型名(ADR-0033 第 5.3 节,`vela/` 开头、一律可忽略)。转换器给旧记录
/// 写的是同一套名字(它经别名用这一份)。
public enum VelaRecordType: String, CaseIterable, Sendable {
    /// 门控裁决
    case gate = "vela/gate"
    /// 一步的观察:计时、采集时刻、外存的图(给模型看的那份是 `user/message`)
    case observation = "vela/observation"
    /// 一条请求的尾部原文(状态块、记忆目录、不常变的话)
    case requestTail = "vela/request-tail"
    /// 干活任务的交付结果与收尾
    case taskRunEnd = "vela/task-run-end"
    /// 结束时的放行记忆
    case gateRules = "vela/gate-rules"
    /// 听写终稿
    case utterance = "vela/utterance"
    /// 听写终稿怎么输进去的
    case injection = "vela/injection"
    /// 听写一场的收尾:做完、被打断、没听到内容,或失败与原因(只给人排查用,没有读它的地方)
    case dictationEnd = "vela/dictation-end"
    /// 模型请求的一次重试
    case retry = "vela/retry"
    /// 改写快路径
    case rewrite = "vela/rewrite"
    /// 重新开始的谱系
    case ledgerRestart = "vela/ledger-restart"
    /// 切回旧对话的谱系
    case ledgerResume = "vela/ledger-resume"
    /// 从这里另开一条对话的谱系(ADR-0059 第四批;记在新开的那场里,`forkedFrom` 是原来那场)
    case ledgerFork = "vela/ledger-fork"
    /// 外部 agent 那边的会话号与目录(ADR-0072):接着做时照它接回,取最后一条
    case externalSession = "vela/external-session"
    /// 压缩映射降级的说明
    case compactionAnomaly = "vela/compaction-anomaly"
}

/// 一条历史条目是不是观察。
extension ConversationItem {
    public var isObservation: Bool {
        if case .observation = self { return true }
        return false
    }
}

/// 事件日志与请求之间的换算。
public enum SessionRequestAssembly {
    /// 历史里最多带几张用户附的图(观察图不占名额)
    public static let userImageLimit = 8
    /// 历史里用户附图的总字节上限(JPEG 原始字节;随请求发时按 base64 再大三分之一)。接口对请求体的上限没查到公开数字,
    /// 这是按保守值定的:超了被拒收的话,图留在历史里,这场对话之后每一句都发不出去
    public static let userImageByteLimit = 6 * 1024 * 1024

    /// 从一场活日志折出给模型的历史。
    public static func history(of session: SessionLog, images: any SessionImageStoring) throws -> SessionHistory {
        let nodes = try session.surface().nodes
        let events = session.snapshotEvents()
        // 面上每个节点折一条消息;空内容的 system / developer / assistant 不产消息、但仍占面上的位置
        // (`deriveEventMessage` 的投影规则:模型回了一条没字也没调用的回复,这一步只承载用量),跳过它接着往下——
        // 不能拿「节点数 == 消息数」当不变式,否则一条空回复之后每次请求都折不出历史
        var pairs: [(node: SessionSeq, message: SessionMessage)] = []
        for node in nodes {
            if let message = try session.deriveEventMessage(events[node.value]) { pairs.append((node, message)) }
        }
        // 开头按事件类型认,不按折出来的消息认:开头是空内容时它不产消息,不能把后面的更新当成开头
        let head = headNode(of: nodes) { events[$0.value] }
        var system: String?
        var items: [ConversationItem] = []
        var seqs: [SessionSeq] = []
        var names: [String: String] = [:]
        var sizes: [String: Int] = [:]
        let thisTurn = currentTurnNodes(nodes, events: events[...])
        let retained = retainedObservation(nodes: thisTurn) { session.eventAt(seq: $0) }
        let latestObservation = latestObservationMessage(in: events).map { Observation(text: text(of: $0.content)) }
        // 工具结果的工具名取自发出它的那条回复里的调用块(结果自己只带调用 id),所以按事件顺序先过一遍回复。
        for event in events {
            if case .assistantMessage(let data) = event.data { note(names: &names, of: data.message.content) }
        }
        for (node, message) in pairs {
            switch message {
            case .system(let m):
                if node == head {
                    system = text(of: m.content)
                } else {
                    items.append(SystemPromptAdmission.reminder(m.content))
                    seqs.append(node)
                }
            case .developer:
                // Vela 不写 developer 消息(工具增删走请求头);出现了也不进请求。
                break
            case .user(let m):
                let body = text(of: m.content)
                if case .runtimeContext = m.source {
                    guard node == retained else { continue }
                    items.append(.observation(selfObservation(message: m, event: events[node.value], events: events,
                                                              session: session.id, images: images)))
                } else {
                    items.append(userItem(body, content: m.content))
                    sizes.merge(imageSizes(of: m.content)) { _, last in last }
                }
                seqs.append(node)
            case .assistant(let m):
                items.append(.assistant(reply(from: m.content)))
                seqs.append(node)
            case .tool(let m):
                items.append(toolResult(of: m, event: session.eventAt(seq: node), names: names))
                seqs.append(node)
            }
        }
        items = limitingUserImages(items, sizes: sizes) { images.get($0, session: session.id) }
        return SessionHistory(system: system, items: items, seqs: seqs, latestObservation: latestObservation,
                              usedCallIDs: Set(names.keys))
    }

    /// 某一条事件之前那一刻给模型看的历史(`seq` 那条不算):把那一时刻的 surface 原样倒出来——从现在的面上把它之后的
    /// 替换逐个倒回去(替换是原位的:倒回去时把替换者换回它盖住的那几个节点),再截到它之前(ADR-0024 4.8 第 9 条,
    /// 按日志复原任一历史请求)。观察同样只带那一刻的最新一份;图不取回,工具结果不带图。
    public static func items(before replySeq: SessionSeq, in session: SessionLog, events: [SessionEvent]? = nil) throws -> [ConversationItem] {
        let events = events ?? session.snapshotEvents()
        guard replySeq.value <= events.count else { return [] }
        let visible = try nodes(before: replySeq, in: session, events: events)
        let head = headNode(of: visible) { events[$0.value] }
        let thisTurn = currentTurnNodes(visible, events: events[..<replySeq.value])
        let retained = retainedObservation(nodes: thisTurn) { events[$0.value] }
        var names: [String: String] = [:]
        for event in events {
            if event.seq >= replySeq { break }
            if case .assistantMessage(let data) = event.data { note(names: &names, of: data.message.content) }
        }
        var items: [ConversationItem] = []
        var sizes: [String: Int] = [:]
        for seq in visible {
            let event = events[seq.value]
            switch event.data {
            case .userMessage(let m):
                if case .runtimeContext = m.source {
                    guard seq == retained else { continue }
                    items.append(.observation(Observation(text: text(of: m.content))))
                } else {
                    items.append(userItem(text(of: m.content), content: m.content))
                    sizes.merge(imageSizes(of: m.content)) { _, last in last }
                }
            case .assistantMessage(let data):
                items.append(.assistant(reply(from: data.message.content)))
            case .toolResult(let data):
                items.append(toolResult(of: data.message, event: event, names: names))
            case .systemMessage(let data):
                guard seq != head, !data.message.content.isEmpty else { continue }
                items.append(SystemPromptAdmission.reminder(data.message.content))
            default:
                break
            }
        }
        return limitingUserImages(items, sizes: sizes) { _ in nil }
    }

    /// 一条用户的话:有图时带上图名,字节留给 `limitingUserImages` 取。
    private static func userItem(_ body: String, content: [ContentBlock]) -> ConversationItem {
        let names = imageNames(of: content)
        return names.isEmpty ? .user(body) : .userWithImages(body, names.map { UserImage(name: $0, jpeg: nil) })
    }

    /// 用户附图从新到旧带,到张数或总字节上限为止,只给留下的取字节。大小取自图片块上记的字节数,
    /// 不靠读图:只记账的那条路不读图,也要和实发的一致
    private static func limitingUserImages(_ items: [ConversationItem], sizes: [String: Int],
                                           load: (String) -> Data?) -> [ConversationItem] {
        var count = userImageLimit
        var bytes = userImageByteLimit
        var result = items
        for index in result.indices.reversed() {
            guard case .userWithImages(let body, let images) = result[index] else { continue }
            var kept: [UserImage] = []
            for image in images.reversed() {
                let size = sizes[image.name] ?? 0
                // 第一张装不下的往前全不带:中间挑着带,模型分不清哪张在哪
                guard count > 0, size <= bytes else { count = 0; break }
                count -= 1
                bytes -= size
                kept.insert(UserImage(name: image.name, jpeg: load(image.name)), at: kept.startIndex)
            }
            result[index] = kept.isEmpty ? .user(body) : .userWithImages(body, kept)
        }
        return result
    }

    private static func imageSizes(of content: [ContentBlock]) -> [String: Int] {
        var sizes: [String: Int] = [:]
        for case .image(let image) in content { sizes[image.attachment.attachmentId] = image.attachment.bytes }
        return sizes
    }

    /// 用户的话的来源:挂钩追加的带是哪个挂钩(与旧记录转换器写的同一个形状);循环自己入账的是用户。
    public static func userSource(hook: String?) -> MessageSource {
        guard let hook else { return .user }
        return .unknown(kind: "vela/hook", fields: .object(["kind": .string("vela/hook"), "hook": .string(hook)]))
    }

    /// 一条消息事件 → 历史条目(system、developer 与非消息事件为 nil)。图不取回,工具结果不知道工具名。
    static func item(of event: SessionEvent) -> ConversationItem? {
        switch event.data {
        case .userMessage(let m):
            if case .runtimeContext = m.source { return .observation(Observation(text: text(of: m.content))) }
            // 单条没有上下文,不截张数;只记账,不取字节
            return userItem(text(of: m.content), content: m.content)
        case .assistantMessage(let data):
            return .assistant(reply(from: data.message.content))
        case .toolResult(let data):
            return toolResult(of: data.message, event: event, names: [:])
        default:
            return nil
        }
    }

    /// 一条观察消息 → 历史条目:图按名字取回;采集时刻与图的名字记在这一步的 `vela/observation` 里(紧排在消息之前)。
    /// 转换器只给幸存的那条写了消息,没有记录时采集时刻取消息入账的时刻。
    static func selfObservation(message: UserMessage, event: SessionEvent, events: [SessionEvent], session: SessionId,
                                images: any SessionImageStoring) -> Observation {
        let record = observationRecord(before: event.seq, in: events)
        let image = (record?["image"]?.stringValue ?? imageName(of: message.content)).flatMap { images.get($0, session: session) }
        let capturedAt = record?["capturedAt"]?.doubleValue ?? Double(event.time) / 1000
        return Observation(text: text(of: message.content), imageJPEG: image, capturedAt: capturedAt)
    }

    /// 日志里最后一条观察消息(不看它还在不在面上)。
    static func latestObservationMessage(in events: [SessionEvent]) -> UserMessage? {
        for event in events.reversed() {
            if case .userMessage(let message) = event.data, case .runtimeContext = message.source { return message }
        }
        return nil
    }

    /// 某条观察消息之前那一刻的观察记录(`vela/observation`):前一条事件不是它时为 nil。
    private static func observationRecord(before seq: SessionSeq, in events: [SessionEvent]) -> [String: JSONValue]? {
        guard seq.value > 0, case .plugin(let record) = events[seq.value - 1].data,
              record.type == VelaRecordType.observation.rawValue, case .object(let fields) = record.data else { return nil }
        return fields
    }

    /// 属于当前这一轮(`events` 里最后一条 `turn/start` 之后)的节点;日志里没有轮界的(旧记录)全算。
    /// 观察只在它那一轮里有效:之后没看屏幕的轮不能再带着上一轮的屏幕(指点时还带着截图)。
    private static func currentTurnNodes(_ nodes: [SessionSeq], events: ArraySlice<SessionEvent>) -> [SessionSeq] {
        let start = events.last { if case .turnStart = $0.data { true } else { false } }?.seq
        guard let start else { return nodes }
        return nodes.filter { start < $0 }
    }

    /// 这些节点(按先后)里最后一条观察的事件序号;一条都没有为 nil。
    private static func retainedObservation(nodes: [SessionSeq], _ eventAt: (SessionSeq) -> SessionEvent?) -> SessionSeq? {
        nodes.reversed().first { node in
            if case .userMessage(let message)? = eventAt(node)?.data, case .runtimeContext = message.source { return true }
            return false
        }
    }

    /// 回复里的调用块 → 调用 id 到工具名。
    private static func note(names: inout [String: String], of blocks: [ContentBlock]) {
        for block in blocks {
            if case .toolCall(let call) = block { names[call.id] = call.name }
        }
    }

    /// 一条工具结果 → 历史条目。成败在消息上,效果分档在结果事件的 `meta.effect`;图不回喂模型。
    private static func toolResult(of message: ToolResultMessage, event: SessionEvent?, names: [String: String]) -> ConversationItem {
        var effect: ActionEffect?
        if case .toolResult(let data)? = event?.data, case .object(let meta)? = data.meta,
           let raw = meta["effect"]?.stringValue {
            effect = Self.effect(named: raw)
        }
        return .toolResult(callID: message.toolCallId, name: names[message.toolCallId] ?? "",
                           result: ToolResult(ok: message.isError != true, detail: text(of: message.content), effect: effect))
    }

    // MARK: - 回复 ↔ 内容块

    /// 模型回复在日志里的内容块:思考、文字(非空才有)、调用;调用参数是模型原样的 JSON 字符串。
    public static func content(of reply: AssistantMessage) -> [ContentBlock] {
        var blocks: [ContentBlock] = []
        if let reasoning = reply.reasoning, !reasoning.isEmpty {
            blocks.append(.reasoning(ReasoningBlock(text: reasoning)))
        }
        if !reply.text.isEmpty {
            blocks.append(.text(TextBlock(text: reply.text)))
        }
        for call in reply.calls {
            blocks.append(.toolCall(ToolCallBlock(id: call.id, name: call.name, arguments: call.arguments.encoded())))
        }
        return blocks
    }

    /// 日志里的回复消息还原成 provider 层的中立形态。参数字符串解不出对象的按空对象(与客户端对非法 JSON 的降级一致)。
    public static func reply(from blocks: [ContentBlock]) -> AssistantMessage {
        var text = ""
        var reasoning: String?
        var calls: [ToolCall] = []
        for block in blocks {
            switch block {
            case .text(let b): text += b.text
            case .reasoning(let b): reasoning = (reasoning ?? "") + b.text
            case .toolCall(let c):
                calls.append(ToolCall(id: c.id, name: c.name, arguments: Self.arguments(c.arguments)))
            default: break
            }
        }
        return AssistantMessage(text: text, calls: calls, reasoning: reasoning)
    }

    /// 模型原样的参数字符串 → 参数对象。
    public static func arguments(_ raw: String) -> JSONValue {
        if let parsed = JSONValue.parse(raw), case .object = parsed { return parsed }
        return .object([:])
    }

    /// 一条 user 消息的正文(文本块依次相接);没有文本块是空串。
    public static func text(of blocks: [ContentBlock]) -> String {
        blocks.reduce(into: "") { text, block in
            if case .text(let b) = block { text += b.text }
        }
    }

    /// 一条消息里外存的图(文件名);没有图为 nil。
    public static func imageName(of blocks: [ContentBlock]) -> String? {
        for block in blocks {
            if case .image(let image) = block { return image.attachment.attachmentId }
        }
        return nil
    }

    /// 一条消息里全部外存图的文件名,按内容块次序。
    static func imageNames(of blocks: [ContentBlock]) -> [String] {
        blocks.compactMap { if case .image(let image) = $0 { image.attachment.attachmentId } else { nil } }
    }

    /// 观察在日志里的内容块:有图时图在前(与请求里图的次序一致),文字在后。
    public static func observationContent(text: String, image: String?) -> [ContentBlock] {
        var blocks: [ContentBlock] = []
        if let image {
            blocks.append(.image(ImageBlock(attachment: ImageAttachmentRef(
                attachmentId: image, mediaType: "image/jpeg", bytes: 0, width: 0, height: 0), offloaded: true)))
        }
        blocks.append(.text(TextBlock(text: text)))
        return blocks
    }

    // MARK: - 效果分档、用量与工具声明

    /// 效果分档在日志里的名字(`meta.effect`),与旧记录转换器经编码器写出的一样:就是枚举名。
    public static func effectName(_ effect: ActionEffect) -> String {
        switch effect {
        case .confirmed: "confirmed"
        case .delivered: "delivered"
        case .uncertain: "uncertain"
        case .rejected: "rejected"
        case .refused: "refused"
        }
    }

    /// 日志里的名字 → 效果分档;不认识的是 nil。
    public static func effect(named raw: String) -> ActionEffect? {
        switch raw {
        case "confirmed": .confirmed
        case "delivered": .delivered
        case "uncertain": .uncertain
        case "rejected": .rejected
        case "refused": .refused
        default: nil
        }
    }

    /// 用量:provider 层的口径 → 日志的(与旧记录转换器同一个映射:input→inputTokens、cachedInput→cacheReadTokens、
    /// reasoningOutput→reasoningTokens)。
    public static func usage(_ usage: TokenUsage) -> SessionCore.TokenUsage {
        SessionCore.TokenUsage(inputTokens: usage.input, outputTokens: usage.output, totalTokens: usage.total,
                               cacheReadTokens: usage.cachedInput, reasoningTokens: usage.reasoningOutput)
    }

    /// 日志里的用量 → provider 层的口径;合计对不上(输入加输出之外还有别的)时仍取日志记的。
    public static func usage(_ usage: SessionCore.TokenUsage) -> TokenUsage {
        TokenUsage(input: usage.inputTokens, output: usage.outputTokens, cachedInput: usage.cacheReadTokens,
                   reasoningOutput: usage.reasoningTokens, total: usage.totalTokens)
    }

    /// 结束原因在逐字流的结束块里的写法:照 DSH `FinishReason`(`{kind}`)——正常结束是 `stop`、停在工具调用上是
    /// `tool-calls`、输出被截断是 `max-tokens`。DSH 的表可合并扩展,接口自有的三种(内容过滤、安全策略、推理中断)
    /// 照接口的原词写;DSH 的 `max-tokens` 可带 `maxTokens`,Vela 不压低上限,不带(ADR-0033 第 13 节)。
    public static func finishReason(_ reason: ModelFinishReason) -> JSONValue {
        .object(["kind": .string(finishKind(reason))])
    }

    private static func finishKind(_ reason: ModelFinishReason) -> String {
        switch reason {
        case .stop: "stop"
        case .toolCalls: "tool-calls"
        case .length: "max-tokens"
        case .contentFilter: "content_filter"
        case .sensitive: "sensitive"
        case .networkError: "network_error"
        case .unknown(let wire): wire
        }
    }

    /// 工具声明在日志里的形状(与旧记录转换器同一个形状):参数是 JSON Schema 对象。
    public static func schema(of spec: ToolSpec) -> ToolSchema {
        var properties: [String: JSONValue] = [:]
        for parameter in spec.parameters {
            properties[parameter.name] = .object([
                "type": .string(parameter.type),
                "description": .string(parameter.description),
            ])
        }
        return ToolSchema(name: spec.name, description: spec.description, parameters: .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(spec.parameters.filter(\.required).map { .string($0.name) }),
        ]), deferLoading: spec.deferred ? true : nil)
    }

    /// 排在请求最前面的那些工具声明:用到才加载的跟在历史里,它们变了不影响前缀缓存
    static func leading(_ tools: [ToolSchema]?) -> [ToolSchema] { (tools ?? []).filter { $0.deferLoading != true } }

    /// 日志里的工具声明还原成 provider 层的声明:只到下发给我模型的那部分(名字、说明、参数)——不下发给模型的
    /// 两个声明(要不要看最新屏幕、能不能并行)不进日志,按默认(要看、不能并行);参数按名字的字典序。
    public static func spec(of schema: ToolSchema) -> ToolSpec {
        var properties: [String: JSONValue] = [:]
        var required: Set<String> = []
        if case .object(let object) = schema.parameters {
            if case .object(let list)? = object["properties"] { properties = list }
            if case .array(let list)? = object["required"] { required = Set(list.compactMap(\.stringValue)) }
        }
        let parameters = properties.keys.sorted().map { name in
            let property = properties[name] ?? .null
            return ToolParam(type: property["type"]?.stringValue ?? "string", name: name,
                             description: property["description"]?.stringValue ?? "", required: required.contains(name))
        }
        return ToolSpec(name: schema.name, description: schema.description, parameters: parameters, deferred: schema.deferLoading == true)
    }
}
