import Foundation

/// 一次观察(传感器每轮产出;与 provider 无关的中立形态)。
public struct Observation: Sendable, Equatable, Codable {
    /// 给模型读的文本(环境信息、AX 快照等,已渲染好)
    public let text: String
    /// 可选截图(JPEG;坐标契约:图像像素 = 屏幕点 1:1)
    public let imageJPEG: Data?
    /// 采集时间(unix 秒)
    public let capturedAt: TimeInterval

    public init(text: String, imageJPEG: Data? = nil, capturedAt: TimeInterval = 0) {
        self.text = text
        self.imageJPEG = imageJPEG
        self.capturedAt = capturedAt
    }
}

/// 模型的一条回复:文本 + 零到多个工具调用(空 = 收口)。
public struct AssistantMessage: Sendable, Equatable, Codable {
    public let text: String
    public let calls: [ToolCall]
    /// 这条回复当时的思考(`reasoning_content`),原样、不改(ADR-0026 第 5 节):客户端开了回传才读、才在下次请求里原样带回。
    /// 没开回传、旧记录、不是模型回出来的(被打断的半句等)都是 nil
    public let reasoning: String?

    public init(text: String, calls: [ToolCall] = [], reasoning: String? = nil) {
        self.text = text
        self.calls = calls
        self.reasoning = reasoning
    }
}

/// 用户随一句话附的图(对话窗口的附件)。
public struct UserImage: Sendable, Equatable, Codable {
    /// 会话附件目录里的文件名
    public let name: String
    /// nil = 该带但没取字节(只为记账,或文件没了)
    public let jpeg: Data?

    public init(name: String, jpeg: Data?) {
        self.name = name
        self.jpeg = jpeg
    }
}

/// 会话日志的一条记录。
public enum ConversationItem: Sendable, Equatable, Codable {
    /// 用户输入(话语/指令)
    case user(String)
    /// 带图的用户输入。另开一个 case 而不是改 `.user`:旧记录的编码逐字不变
    case userWithImages(String, [UserImage])
    /// 传感器观察(屏幕/环境)
    case observation(Observation)
    /// 模型回复
    case assistant(AssistantMessage)
    /// 工具结果(callID 与 assistant 里的调用配对)
    case toolResult(callID: String, name: String, result: ToolResult)
}

/// 会话日志(总账,ADR-0024 4.8):带连续序号的只追加日志,是 Agent 的唯一事实来源。
/// 每条带「怎么加入模型视图」的标记;同一本账有两种读法——
/// 原样投影(`items`,给人看:会话记录、消息列表回填)与模型投影(`compactedForModel`,发给模型)。
public struct Conversation: Sendable, Equatable, Codable {
    public internal(set) var entries: [LedgerEntry]

    /// 从一串条目新开一本账:全部 append,序号从 1 起连续。
    public init(items: [ConversationItem] = []) {
        self.entries = items.enumerated().map { LedgerEntry(seq: $0.offset + 1, kind: .item($0.element, .append)) }
    }

    /// 从已有的账条目重建(序号可以有缺口——旧段清理后;但必须严格递增)。
    public init(entries: [LedgerEntry]) throws(LedgerOrderError) {
        try LedgerFolding.validateOrder(entries)
        self.entries = entries
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([LedgerEntry].self, forKey: .entries)
        do {
            try LedgerFolding.validateOrder(entries)
        } catch {
            throw DecodingError.dataCorruptedError(forKey: .entries, in: container, debugDescription: error.description)
        }
        self.entries = entries
    }

    /// 下一条入账的序号。
    public var nextSeq: Int { (entries.last?.seq ?? 0) + 1 }

    /// 原样投影:所有 append 起源的条目按序号排,忽略 replace。
    public var items: [ConversationItem] { LedgerFolding.verbatim(entries) }

    public func appending(_ item: ConversationItem) -> Conversation {
        var copy = self
        copy.append(item)
        return copy
    }

    /// 追加一条 append 条目,返回它的序号。
    @discardableResult
    public mutating func append(_ item: ConversationItem) -> Int {
        let seq = nextSeq
        entries.append(LedgerEntry(seq: seq, kind: .item(item, .append)))
        return seq
    }

    /// 追加一条替换:盖住 `covered` 里的序号(按模型视图顺序),本条在模型视图里顶替那一段。
    /// 盖多条、或给了 `summary`(摘要压缩)时,先追加一条留底记录(来历 + 完整清单),再追加带 replace 标记、
    /// 显式引用它的条目;只盖一条又没给来历时标记本身就是清单(瘦身短版)。`summary` 里的清单不用,以 `covered` 为准。
    /// 只追加,被盖的条目仍在账上、仍在原样投影里。返回替换条目的序号。
    /// 本条在模型视图里的位置见 `LedgerFolding.model`(盖不连续的几条时落在第一条被盖条目处)。
    /// - Throws: `LedgerReplacementError`,账不变:清单为空(`emptyCover`)、有重复(`duplicateSeq`)、
    ///   序号不在账上(`seqNotOnLedger`)、指向留底记录(`seqNotItem`)、已不在当前模型视图里(`seqNotInView`)、
    ///   顺序与模型视图不一致(`coverOutOfViewOrder`)。
    @discardableResult
    public mutating func appendReplacement(
        _ item: ConversationItem, covering covered: [Int], summary: SummaryProvenance? = nil
    ) throws(LedgerReplacementError) -> Int {
        let anchor = try LedgerFolding.anchorForCover(covered, in: entries)
        let first = covered[0], last = covered[covered.count - 1]
        var summarySeq: Int?
        if covered.count > 1 || summary != nil {
            let record = CompactionSummary(covered: covered, tokensBefore: summary?.tokensBefore,
                                           model: summary?.model, draft: summary?.draft)
            summarySeq = appendUnchecked(.compactionSummary(record))
        }
        let seq = nextSeq
        entries.append(LedgerEntry(seq: seq, kind: .item(item, .replace(firstSeq: first, lastSeq: last, anchorSeq: anchor,
                                                                        summarySeq: summarySeq))))
        return seq
    }

    public func appendingReplacement(
        _ item: ConversationItem, covering covered: [Int], summary: SummaryProvenance? = nil
    ) throws(LedgerReplacementError) -> Conversation {
        var copy = self
        try copy.appendReplacement(item, covering: covered, summary: summary)
        return copy
    }

    /// 追加一条不经替换校验的账条目(压缩开始 / 结束、请求配置;带请求戳的模型回复),返回序号。
    /// `hook`:这条是哪个挂钩追加的(ADR-0028),循环自己入账不传。
    /// 只给本模块的循环与压缩器用:替换必须走 `appendReplacement` 校验。
    @discardableResult
    mutating func appendUnchecked(_ kind: LedgerEntry.Kind, requestStamp: RequestStamp? = nil, hook: String? = nil,
                                  usage: TokenUsage? = nil, interrupted: Bool = false) -> Int {
        let seq = nextSeq
        entries.append(LedgerEntry(seq: seq, kind: kind, requestStamp: requestStamp, hook: hook,
                                   usage: usage, interrupted: interrupted))
        return seq
    }

    /// 批量追加只盖一条的替换(工具结果瘦身用,ADR-0024 4.8 第 4 条):整批只折一次模型视图,
    /// 不像逐条 `appendReplacement` 那样每条重折一遍。每条盖的序号须互不相同、都在当前模型视图里;
    /// 各条锚点取被盖条目的锚点。先整批校验、再追加——校验失败时账不变。
    mutating func appendSingleReplacements(
        _ replacements: [(covered: Int, item: ConversationItem)]
    ) throws(LedgerReplacementError) {
        let anchors = Dictionary(uniqueKeysWithValues: LedgerFolding.model(entries).view.map { ($0.seq, $0.anchor) })
        var seen = Set<Int>()
        for (seq, _) in replacements {
            guard seen.insert(seq).inserted else { throw .duplicateSeq(seq) }
            guard anchors[seq] != nil else { throw .seqNotInView(seq) }
        }
        for (seq, item) in replacements {
            entries.append(LedgerEntry(seq: nextSeq, kind: .item(item, .replace(firstSeq: seq, lastSeq: seq, anchorSeq: anchors[seq]!))))
        }
    }

    func appendingSingleReplacements(
        _ replacements: [(covered: Int, item: ConversationItem)]
    ) throws(LedgerReplacementError) -> Conversation {
        var copy = self
        try copy.appendSingleReplacements(replacements)
        return copy
    }

    /// 模型投影(发给模型的视图):折叠 replace,再套观察规则——只保留最近 `keep` 条观察,更早的丢弃
    /// (工具执行后屏幕已变,旧观察只会误导模型并烧 token;账本身不丢)。
    public func compactedForModel(keepingLatestObservations keep: Int = 1) -> [ConversationItem] {
        modelProjection(keepingLatestObservations: keep).map(\.item)
    }

    /// 折叠模型投影时发现的账面问题(留底清单缺失、对不上、没有归属;替换标记的锚点晚于本条或小于 1)。
    /// 出问题的替换什么也不盖、以本条序号为锚点接在末尾;
    /// 调用方据此记警告(第 3 步接到 AgentLoop)。账正常时为空。
    public var foldIssues: [LedgerFoldIssue] { LedgerFolding.model(entries).issues }

    /// 剥离观察里的截图字节,文本保留(会话记录里截图另存成文件、拼账读回的没有图;内存里的账同样剥离)。序号与标记不变。
    public func strippingImages() -> Conversation {
        var copy = self
        copy.entries = entries.map { entry in
            guard case .item(.observation(let obs), let mark) = entry.kind, obs.imageJPEG != nil else { return entry }
            let stripped = Observation(text: obs.text, imageJPEG: nil, capturedAt: obs.capturedAt)
            return LedgerEntry(seq: entry.seq, kind: .item(.observation(stripped), mark), requestStamp: entry.requestStamp)
        }
        return copy
    }
}
