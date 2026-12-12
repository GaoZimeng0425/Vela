import Foundation

/// 条目怎么加入模型视图(ADR-0024 4.8 第 1 条)。
public enum ModelViewMark: Sendable, Equatable, Codable {
    /// 接在模型视图后面(默认)
    case append
    /// 把模型视图里被盖住的那段换成本条。写首尾两条的序号;
    /// 完整的被盖序号清单在紧挨着的留底记录里(`LedgerEntry.Kind.coverList`),折叠以清单为准。
    /// `anchorSeq` 是本条在原始时间线上的位置(锚点):所盖条目锚点里最小的——append 条目的锚点是自己的序号,
    /// 替换条目的锚点是它自己记下的这个值。入账时算好记下,被盖条目(连同中间的替换条目)随旧段清理掉之后,
    /// 折叠仍靠它把本条放回原处
    case replace(firstSeq: Int, lastSeq: Int, anchorSeq: Int)
}

/// 账上的一条:连续序号 + 内容。序号只增不减,不随清理、替换改变。
public struct LedgerEntry: Sendable, Equatable, Codable {
    public enum Kind: Sendable, Equatable, Codable {
        /// 会话条目,带加入模型视图的标记
        case item(ConversationItem, ModelViewMark)
        /// 留底记录:一次替换盖住哪些序号(完整清单,按模型视图顺序)。
        /// 不进任何投影;第 3 步扩成 compaction-summary(token 数、模型、摘要原稿)
        case coverList([Int])
    }

    public let seq: Int
    public let kind: Kind

    public init(seq: Int, kind: Kind) {
        self.seq = seq
        self.kind = kind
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
    /// 序号指向的是留底记录,不是会话条目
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
        case .seqNotItem(let seq): "被盖序号 #\(seq) 是留底记录,不是会话条目"
        case .seqNotInView(let seq): "被盖序号 #\(seq) 已不在模型视图里"
        case .coverOutOfViewOrder(let seq): "被盖序号 #\(seq) 与模型视图顺序不一致"
        }
    }
}

/// 折叠模型投影时发现的账面问题。折叠照常完成(出问题的替换什么也不盖,宁可多留),
/// 问题交给调用方记警告,不静默。
public enum LedgerFoldIssue: Sendable, Equatable, CustomStringConvertible {
    /// 盖多条的 replace 前面没有紧挨着的留底清单
    case coverListMissing(replaceSeq: Int)
    /// 紧挨着的留底清单首尾与 replace 标记对不上
    case coverListMismatch(replaceSeq: Int, coverList: [Int])
    /// 留底清单后面紧跟的不是 replace 条目,清单没有归属
    case coverListOrphaned(coverListSeq: Int)
    /// replace 标记里的锚点晚于本条序号(锚点只能取自已入账的条目)
    case anchorAfterEntry(replaceSeq: Int, anchorSeq: Int)
    /// replace 标记里的锚点小于 1(序号从 1 起)
    case anchorNotPositive(replaceSeq: Int, anchorSeq: Int)

    public var description: String {
        switch self {
        case .coverListMissing(let seq): "替换 #\(seq) 盖多条却没有留底清单,未折叠"
        case .coverListMismatch(let seq, let list): "替换 #\(seq) 与留底清单 \(list) 首尾对不上,未折叠"
        case .coverListOrphaned(let seq): "留底清单 #\(seq) 后面没有替换条目"
        case .anchorAfterEntry(let seq, let anchor): "替换 #\(seq) 的锚点 #\(anchor) 晚于它自己,未折叠"
        case .anchorNotPositive(let seq, let anchor): "替换 #\(seq) 的锚点 \(anchor) 小于 1,未折叠"
        }
    }
}
