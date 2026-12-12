import Foundation

/// 两个投影的折叠(纯函数,ADR-0024 4.8 第 2 条)。
enum LedgerFolding {
    /// 模型视图里的一条:序号、锚点、内容。
    /// 锚点 = 它在原始时间线上的位置:append 条目是自己的序号;替换条目是标记里记下的 `anchorSeq`。
    /// 视图按锚点严格递增:append 序号递增;替换只能盖视图里现有的条目、按视图顺序(入账时校验),
    /// 锚点取第一条被盖条目的锚点。折叠时一律先拿掉被盖条目、再按锚点插回。
    ///
    /// 清理(删掉已不在视图里的条目)前后落点相同,只在删除集合满足下面任一条时成立:
    /// - 按序号前缀清理:只删序号小于某个界线、且已不在视图里的条目;
    /// - 删除集合闭包:删一条替换,就连同它逐层盖住的条目一起删;留底清单只随自己那条替换删。
    /// 任意挑着删(比如删掉替换却留着它盖住的旧条目)不保证。第 3 步按段清理必须从最旧的段删起,
    /// 才落在第一种情形里。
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
    /// 遇到 replace:按清单把被盖的条目从视图里拿掉(已不在账上的序号直接跳过),
    /// 再把本条插到第一个锚点大于它的条目前面(没有就放末尾)。
    /// 被盖的不连续时(比如盖 #1、#3,#2 夹在中间),本条落在原 #1 处,#2 留在它后面。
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
                // 锚点取自已入账的条目,只能落在 1...本条序号;越界说明账被改坏,与清单问题同样处理
                let anchorOK = anchor >= 1 && anchor <= entry.seq
                if anchor > entry.seq { issues.append(.anchorAfterEntry(replaceSeq: entry.seq, anchorSeq: anchor)) }
                if anchor < 1 { issues.append(.anchorNotPositive(replaceSeq: entry.seq, anchorSeq: anchor)) }
                guard anchorOK, let covered = coveredSeqs(replaceSeq: entry.seq, first: first, last: last,
                                                          adjacent: adjacent?.list, issues: &issues) else {
                    // 账面有问题:什么也不盖,标记里的锚点也不信——以本条序号为锚点,接在末尾
                    view.append(ViewSlot(seq: entry.seq, anchor: entry.seq, item: item))
                    continue
                }
                view = replacing(covered: Set(covered), in: view,
                                 with: ViewSlot(seq: entry.seq, anchor: anchor, item: item))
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
        var rest = view.filter { !covered.contains($0.seq) }
        rest.insert(slot, at: rest.firstIndex { $0.anchor > slot.anchor } ?? rest.endIndex)
        return rest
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

    /// 追加替换前校验被盖清单,返回新替换条目的锚点(第一条被盖条目的锚点)。
    /// 清单要非空、不重复,每个序号都在账上、指向会话条目、仍在当前模型视图里,且顺序与视图一致
    /// ——这样视图按锚点递增的不变式才保得住。
    static func anchorForCover(_ covered: [Int], in entries: [LedgerEntry]) throws(LedgerReplacementError) -> Int {
        guard !covered.isEmpty else { throw .emptyCover }
        var seen = Set<Int>()
        for seq in covered {
            guard seen.insert(seq).inserted else { throw .duplicateSeq(seq) }
            guard let entry = entry(seq, in: entries) else { throw .seqNotOnLedger(seq) }
            guard case .item = entry.kind else { throw .seqNotItem(seq) }
        }
        let view = model(entries).view
        let positions = Dictionary(uniqueKeysWithValues: view.enumerated().map { ($0.element.seq, $0.offset) })
        var previous = -1
        for seq in covered {
            guard let position = positions[seq] else { throw .seqNotInView(seq) }
            guard position > previous else { throw .coverOutOfViewOrder(seq) }
            previous = position
        }
        return view[positions[covered[0]]!].anchor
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
