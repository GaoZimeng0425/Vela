import Foundation

/// 条目怎么加入模型视图(ADR-0024 4.8 第 1 条)。
public enum ModelViewMark: Sendable, Equatable, Codable {
    /// 接在模型视图后面(默认)
    case append
    /// 把模型视图里被盖住的那段换成本条。只写首尾两条的序号;
    /// 完整的被盖序号清单在紧挨着的留底记录里(`LedgerEntry.Kind.coverList`),折叠以清单为准
    case replace(firstSeq: Int, lastSeq: Int)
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

// MARK: - 两个投影的折叠(纯函数)

enum LedgerFolding {
    /// 原样投影:所有 append 起源的条目按序号排,忽略 replace 与留底记录。
    static func verbatim(_ entries: [LedgerEntry]) -> [ConversationItem] {
        entries.compactMap { entry in
            guard case .item(let item, .append) = entry.kind else { return nil }
            return item
        }
    }

    /// 模型投影(未套观察规则):从头折到尾。
    /// 遇到 replace:按清单把被盖的条目从视图里拿掉(已不在账上的序号直接跳过),本条放在被盖那段的位置。
    static func model(_ entries: [LedgerEntry]) -> [(seq: Int, item: ConversationItem)] {
        var view: [(seq: Int, item: ConversationItem)] = []
        var lastCoverList: [Int]?
        for entry in entries {
            switch entry.kind {
            case .coverList(let seqs):
                lastCoverList = seqs
            case .item(let item, .append):
                view.append((entry.seq, item))
                lastCoverList = nil
            case .item(let item, .replace(let first, let last)):
                let covered = coveredSeqs(first: first, last: last, adjacentList: lastCoverList)
                lastCoverList = nil
                let insertAt = view.firstIndex { covered.contains($0.seq) } ?? view.endIndex
                let kept = view.enumerated().filter { !covered.contains($0.element.seq) }
                let before = kept.filter { $0.offset < insertAt }.map(\.element)
                let after = kept.filter { $0.offset > insertAt }.map(\.element)
                view = before + [(entry.seq, item)] + after
            }
        }
        return view
    }

    /// 被盖序号:紧挨着的留底清单首尾与标记对得上就用它;只盖一条时标记本身就是清单;
    /// 都不满足(清单缺失或对不上)就什么也不盖——宁可多留,不偷偷丢历史。
    private static func coveredSeqs(first: Int, last: Int, adjacentList: [Int]?) -> Set<Int> {
        if let list = adjacentList, list.first == first, list.last == last { return Set(list) }
        if first == last { return [first] }
        return []
    }

    /// 观察规则:只保留最近 `keep` 条观察(ADR-0011 第 2 条)。
    static func keepingLatestObservations(_ items: [ConversationItem], keep: Int) -> [ConversationItem] {
        let observationIndices = items.indices.filter {
            if case .observation = items[$0] { return true }
            return false
        }
        let dropped = Set(observationIndices.dropLast(keep))
        return items.indices.filter { !dropped.contains($0) }.map { items[$0] }
    }

    static func validateOrder(_ entries: [LedgerEntry]) throws(LedgerOrderError) {
        for (previous, entry) in zip(entries, entries.dropFirst()) where entry.seq <= previous.seq {
            throw LedgerOrderError(seq: entry.seq, previousSeq: previous.seq)
        }
    }
}
