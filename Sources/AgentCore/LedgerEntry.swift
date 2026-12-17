import Foundation

/// 条目怎么加入模型视图(ADR-0024 4.8 第 1 条)。
public enum ModelViewMark: Sendable, Equatable, Codable {
    /// 接在模型视图后面(默认)
    case append
    /// 把模型视图里被盖住的那段换成本条。写首尾两条的序号;盖多条时完整的被盖序号清单在留底记录里
    /// (`LedgerEntry.Kind.compactionSummary`),`summarySeq` 显式写明是哪一条——不靠「紧挨着」认归属:
    /// 崩溃落在留底与检查点之间会留下没有归属的留底,按位置认会被后来的替换误配。只盖一条时为 nil,标记本身就是清单。
    /// `anchorSeq` 是本条在原始时间线上的位置(锚点):所盖条目锚点里最小的——append 条目的锚点是自己的序号,
    /// 替换条目的锚点是它自己记下的这个值。入账时算好记下,被盖条目(连同中间的替换条目)随旧段清理掉之后,
    /// 折叠仍靠它把本条放回原处
    case replace(firstSeq: Int, lastSeq: Int, anchorSeq: Int, summarySeq: Int? = nil)
}

/// 账上的一条:连续序号 + 内容。序号只增不减,不随清理、替换改变。
public struct LedgerEntry: Sendable, Equatable, Codable {
    public enum Kind: Sendable, Equatable, Codable {
        /// 会话条目,带加入模型视图的标记
        case item(ConversationItem, ModelViewMark)
        /// 压缩开始(当锁,ADR-0024 4.8 第 6 条第 1 项);不进任何投影
        case compactionStart(CompactionStart)
        /// 留底(第 6 条第 2 项):一次替换盖住哪些序号(完整清单,按模型视图顺序)与摘要的来历;不进任何投影
        case compactionSummary(CompactionSummary)
        /// 压缩结束(解锁,第 6 条第 4 项;摘要失败时带原因);不进任何投影
        case compactionEnd(CompactionEnd)
        /// 请求配置(第 9 条):系统提示词、工具清单、模型;不进任何投影
        case request(RequestConfig)
    }

    public let seq: Int
    public let kind: Kind
    /// 模型回复才有:回应的是哪条请求配置、实际发出了哪些条目、尾部状态块原文(ADR-0024 4.8 第 9 条)
    public let requestStamp: RequestStamp?
    /// 这条用户的话是哪个挂钩追加的(ADR-0028 第 4 节):标记记在条目上与会话记录里,给界面看,不给模型看。
    /// 循环自己入账的为 nil,落盘时不写这个字段
    public let hook: String?
    /// 模型回复才有:接口回报的这次请求的用量(ADR-0026 第 3 节);旧记录、没回报的为 nil。不进任何投影
    public let usage: TokenUsage?
    /// 这条回复是被打断时已说出的那半句(ADR-0026 4.3):标记记在条目上与会话记录里;模型看到的就是那半句文字。默认 false,落盘时不写
    public let interrupted: Bool

    public init(seq: Int, kind: Kind, requestStamp: RequestStamp? = nil, hook: String? = nil,
                usage: TokenUsage? = nil, interrupted: Bool = false) {
        self.seq = seq
        self.kind = kind
        self.requestStamp = requestStamp
        self.hook = hook
        self.usage = usage
        self.interrupted = interrupted
    }

    private enum CodingKeys: String, CodingKey { case seq, kind, requestStamp, hook, usage, interrupted }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(Int.self, forKey: .seq)
        kind = try container.decode(Kind.self, forKey: .kind)
        requestStamp = try container.decodeIfPresent(RequestStamp.self, forKey: .requestStamp)
        hook = try container.decodeIfPresent(String.self, forKey: .hook)
        usage = try container.decodeIfPresent(TokenUsage.self, forKey: .usage)
        interrupted = try container.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seq, forKey: .seq)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(requestStamp, forKey: .requestStamp)
        try container.encodeIfPresent(hook, forKey: .hook)
        try container.encodeIfPresent(usage, forKey: .usage)
        if interrupted { try container.encode(true, forKey: .interrupted) }
    }

    /// 会话条目本身(其余种类为 nil)。
    public var item: ConversationItem? {
        if case .item(let item, _) = kind { return item }
        return nil
    }
}

/// 账的序号不是严格递增(解码或从条目重建时校验)。
public struct LedgerOrderError: Error, Equatable, CustomStringConvertible {
    /// 违反递增的那一条的序号与它前一条的序号
    public let seq: Int
    public let previousSeq: Int

    public var description: String { "账的序号必须严格递增:#\(seq) 排在 #\(previousSeq) 之后" }
}

/// 追加替换时被盖清单不合法(`Conversation.appendReplacement`)。
public enum LedgerReplacementError: Error, Equatable, CustomStringConvertible {
    /// 清单为空:一条替换至少盖一条
    case emptyCover
    /// 序号不在账上(不小于下一条序号,或已随旧段清理)
    case seqNotOnLedger(Int)
    /// 序号在清单里出现了不止一次
    case duplicateSeq(Int)
    /// 序号指向的不是会话条目(压缩记录或请求配置)
    case seqNotItem(Int)
    /// 序号指向的条目已不在模型视图里(早被别的替换盖住了)
    case seqNotInView(Int)
    /// 清单顺序与模型视图顺序不一致:这个序号在视图里排在清单里它前一个序号之前
    case coverOutOfViewOrder(Int)

    public var description: String {
        switch self {
        case .emptyCover: "替换的被盖清单为空"
        case .seqNotOnLedger(let seq): "被盖序号 #\(seq) 不在账上"
        case .duplicateSeq(let seq): "被盖序号 #\(seq) 重复"
        case .seqNotItem(let seq): "被盖序号 #\(seq) 不是会话条目"
        case .seqNotInView(let seq): "被盖序号 #\(seq) 已不在模型视图里"
        case .coverOutOfViewOrder(let seq): "被盖序号 #\(seq) 与模型视图顺序不一致"
        }
    }
}

/// 折叠模型投影时发现的账面问题。折叠照常完成(出问题的替换什么也不盖,宁可多留),
/// 问题交给调用方记警告,不静默。没有替换引用的留底(崩溃落在留底与检查点之间)不算问题:它不起作用。
public enum LedgerFoldIssue: Sendable, Equatable, CustomStringConvertible {
    /// 盖多条的 replace 没写留底序号,或写的序号不是本条之前的留底记录
    case coverListMissing(replaceSeq: Int)
    /// 引用的留底清单首尾与 replace 标记对不上
    case coverListMismatch(replaceSeq: Int, coverList: [Int])
    /// replace 标记里的锚点晚于本条序号(锚点只能取自已入账的条目)
    case anchorAfterEntry(replaceSeq: Int, anchorSeq: Int)
    /// replace 标记里的锚点小于 1(序号从 1 起)
    case anchorNotPositive(replaceSeq: Int, anchorSeq: Int)

    public var description: String {
        switch self {
        case .coverListMissing(let seq): "替换 #\(seq) 盖多条却找不到它的留底清单,未折叠"
        case .coverListMismatch(let seq, let list): "替换 #\(seq) 与留底清单 \(list) 首尾对不上,未折叠"
        case .anchorAfterEntry(let seq, let anchor): "替换 #\(seq) 的锚点 #\(anchor) 晚于它自己,未折叠"
        case .anchorNotPositive(let seq, let anchor): "替换 #\(seq) 的锚点 \(anchor) 小于 1,未折叠"
        }
    }
}
