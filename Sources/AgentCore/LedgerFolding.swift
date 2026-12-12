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
    /// - 删除集合闭包:删一条替换,就连同它逐层盖住的条目一起删;留底记录只随引用它的那条替换删。
    /// 任意挑着删(比如删掉替换却留着它盖住的旧条目)不保证。第 3 步按段清理必须从最旧的段删起,
    /// 才落在第一种情形里。
    struct ViewSlot {
        let seq: Int
        let anchor: Int
        let item: ConversationItem
    }

    /// 原样投影:所有 append 起源的条目按序号排,忽略 replace、压缩记录与请求配置。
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
    /// 盖多条的清单按标记里的 `summarySeq` 取(显式引用,不按位置认);压缩记录与请求配置不进视图。
    static func model(_ entries: [LedgerEntry]) -> (view: [ViewSlot], issues: [LedgerFoldIssue]) {
        var view: [ViewSlot] = []
        var issues: [LedgerFoldIssue] = []
        var summaries: [Int: [Int]] = [:]
        for entry in entries {
            switch entry.kind {
            case .compactionSummary(let summary):
                summaries[entry.seq] = summary.covered
            case .compactionStart, .compactionEnd, .request:
                continue
            case .item(let item, .append):
                view.append(ViewSlot(seq: entry.seq, anchor: entry.seq, item: item))
            case .item(let item, .replace(let first, let last, let anchor, let summarySeq)):
                // 锚点取自已入账的条目,只能落在 1...本条序号;越界说明账被改坏,与清单问题同样处理
                let anchorOK = anchor >= 1 && anchor <= entry.seq
                if anchor > entry.seq { issues.append(.anchorAfterEntry(replaceSeq: entry.seq, anchorSeq: anchor)) }
                if anchor < 1 { issues.append(.anchorNotPositive(replaceSeq: entry.seq, anchorSeq: anchor)) }
                // 留底只能引用本条之前已入账的那条(字典里只有已经走过的)
                let list = summarySeq.flatMap { $0 < entry.seq ? summaries[$0] : nil }
                guard anchorOK, let covered = coveredSeqs(replaceSeq: entry.seq, first: first, last: last,
                                                          summarySeq: summarySeq, list: list, issues: &issues) else {
                    // 账面有问题:什么也不盖,标记里的锚点也不信——以本条序号为锚点,接在末尾
                    view.append(ViewSlot(seq: entry.seq, anchor: entry.seq, item: item))
                    continue
                }
                view = replacing(covered: Set(covered), in: view,
                                 with: ViewSlot(seq: entry.seq, anchor: anchor, item: item))
            }
        }
        return (view, issues)
    }

    /// 被盖序号:写了留底序号就用那份清单(首尾须与标记对得上);没写时只盖一条的标记本身就是清单。
    /// 其余(盖多条却没写或找不到留底、清单首尾对不上)返回 nil 并记一条问题——什么也不盖,宁可多留,不偷偷丢历史。
    private static func coveredSeqs(
        replaceSeq: Int, first: Int, last: Int, summarySeq: Int?, list: [Int]?, issues: inout [LedgerFoldIssue]
    ) -> [Int]? {
        if let list {
            guard list.first == first, list.last == last else {
                issues.append(.coverListMismatch(replaceSeq: replaceSeq, coverList: list))
                return nil
            }
            return list
        }
        if summarySeq == nil, first == last { return [first] }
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
        let kept = keptIndices(items, keep: keep)
        return kept.map { items[$0] }
    }

    /// 同上,交回留下的那些的标识(与 `items` 一一对应的 `ids`)。
    static func keepingLatestObservations<ID>(_ ids: [ID], items: [ConversationItem], keep: Int) -> [ID] {
        keptIndices(items, keep: keep).map { ids[$0] }
    }

    private static func keptIndices(_ items: [ConversationItem], keep: Int) -> [Int] {
        let observationIndices = items.indices.filter {
            if case .observation = items[$0] { return true }
            return false
        }
        let dropped = Set(observationIndices.dropLast(max(0, keep)))
        return items.indices.filter { !dropped.contains($0) }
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
    static func entry(_ seq: Int, in entries: [LedgerEntry]) -> LedgerEntry? {
        var low = entries.startIndex, high = entries.endIndex
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].seq < seq { low = mid + 1 } else { high = mid }
        }
        return low < entries.endIndex && entries[low].seq == seq ? entries[low] : nil
    }
}
