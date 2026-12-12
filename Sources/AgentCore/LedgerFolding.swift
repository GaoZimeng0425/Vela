import Foundation

/// 两个投影的折叠(纯函数,ADR-0024 4.8 第 2 条)。
enum LedgerFolding {
    /// 模型视图里的一条:序号、锚点、内容。
    /// 锚点 = 它在原始时间线上的位置:append 条目是自己的序号;替换条目是标记里记下的 `anchorSeq`。
    /// 视图按锚点严格递增(append 序号递增;替换落在第一条被盖条目处、锚点取被盖的最小锚点),
    /// 所以被盖条目全被清理掉时,按锚点插回的位置与清理前相同。
    struct ViewSlot {
        let seq: Int
        let anchor: Int
        let item: ConversationItem
    }

    /// 原样投影:所有 append 起源的条目按序号排,忽略 replace 与留底记录。
    static func verbatim(_ entries: [LedgerEntry]) -> [ConversationItem] {
        entries.compactMap { entry in
            guard case .item(let item, .append) = entry.kind else { return nil }
            return item
        }
    }

    /// 模型投影(未套观察规则):从头折到尾,顺带收集账面问题。
    ///
    /// 遇到 replace:按清单把被盖的条目从视图里拿掉(已不在账上的序号直接跳过),本条放在:
    /// - 视图里还有被盖条目时:第一个仍在视图里的被盖条目的位置。被盖的不连续时(比如盖 #1、#3,#2 夹在中间),
    ///   本条落在 #1 处,#2 留在它后面;
    /// - 被盖条目全都不在了(旧段已清理):第一个锚点大于本条锚点的条目前面;没有就放末尾。
    static func model(_ entries: [LedgerEntry]) -> (view: [ViewSlot], issues: [LedgerFoldIssue]) {
        var view: [ViewSlot] = []
        var issues: [LedgerFoldIssue] = []
        var pendingList: (seq: Int, list: [Int])?
        for entry in entries {
            if case .coverList(let list) = entry.kind {
                if let orphan = pendingList { issues.append(.coverListOrphaned(coverListSeq: orphan.seq)) }
                pendingList = (entry.seq, list)
                continue
            }
            guard case .item(let item, let mark) = entry.kind else { continue }
            // 留底清单只归紧挨着的下一条(序号正好差 1):它的替换条目被清理掉后,清单不会错挂到别的条目上
            let adjacent = pendingList.flatMap { $0.seq + 1 == entry.seq ? $0 : nil }
            if let stranded = pendingList, adjacent == nil {
                issues.append(.coverListOrphaned(coverListSeq: stranded.seq))
            }
            pendingList = nil
            switch mark {
            case .append:
                if let orphan = adjacent { issues.append(.coverListOrphaned(coverListSeq: orphan.seq)) }
                view.append(ViewSlot(seq: entry.seq, anchor: entry.seq, item: item))
            case .replace(let first, let last, let anchor):
                let slot = ViewSlot(seq: entry.seq, anchor: anchor, item: item)
                guard let covered = coveredSeqs(replaceSeq: entry.seq, first: first, last: last,
                                                adjacent: adjacent?.list, issues: &issues) else {
                    view.append(slot)  // 账面有问题:什么也不盖,标记里的锚点也不信,接在末尾
                    continue
                }
                view = replacing(covered: Set(covered), in: view, with: slot)
            }
        }
        if let orphan = pendingList { issues.append(.coverListOrphaned(coverListSeq: orphan.seq)) }
        return (view, issues)
    }

    /// 被盖序号:有紧挨着的留底清单,首尾与标记对得上就用它;没有清单时只盖一条的标记本身就是清单。
    /// 其余(盖多条却没清单、清单首尾对不上)返回 nil 并记一条问题——什么也不盖,宁可多留,不偷偷丢历史。
    private static func coveredSeqs(
        replaceSeq: Int, first: Int, last: Int, adjacent: [Int]?, issues: inout [LedgerFoldIssue]
    ) -> [Int]? {
        if let list = adjacent {
            guard list.first == first, list.last == last else {
                issues.append(.coverListMismatch(replaceSeq: replaceSeq, coverList: list))
                return nil
            }
            return list
        }
        if first == last { return [first] }
        issues.append(.coverListMissing(replaceSeq: replaceSeq))
        return nil
    }

    private static func replacing(covered: Set<Int>, in view: [ViewSlot], with slot: ViewSlot) -> [ViewSlot] {
        let insertAt = view.firstIndex { covered.contains($0.seq) }
            ?? view.firstIndex { $0.anchor > slot.anchor }
            ?? view.endIndex
        let before = view[..<insertAt].filter { !covered.contains($0.seq) }
        let after = view[insertAt...].filter { !covered.contains($0.seq) }
        return before + [slot] + after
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

    /// 追加替换前校验被盖清单(非空、不重复、每个序号都在账上且指向会话条目),返回新替换条目的锚点。
    static func anchorForCover(_ covered: [Int], in entries: [LedgerEntry]) throws(LedgerReplacementError) -> Int {
        guard !covered.isEmpty else { throw .emptyCover }
        var seen = Set<Int>()
        var anchor = Int.max
        for seq in covered {
            guard seen.insert(seq).inserted else { throw .duplicateSeq(seq) }
            guard let entry = entry(seq, in: entries) else { throw .seqNotOnLedger(seq) }
            switch entry.kind {
            case .item(_, .append): anchor = min(anchor, seq)
            case .item(_, .replace(_, _, let replacedAnchor)): anchor = min(anchor, replacedAnchor)
            case .coverList: throw .seqNotItem(seq)
            }
        }
        return anchor
    }

    /// 按序号二分查找(账的序号严格递增)。
    private static func entry(_ seq: Int, in entries: [LedgerEntry]) -> LedgerEntry? {
        var low = entries.startIndex, high = entries.endIndex
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].seq < seq { low = mid + 1 } else { high = mid }
        }
        return low < entries.endIndex && entries[low].seq == seq ? entries[low] : nil
    }
}
