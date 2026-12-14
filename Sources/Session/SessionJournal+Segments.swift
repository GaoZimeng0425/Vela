import Foundation
import AgentCore

// 主 Agent 记录的分段清理(ADR-0024 4.8 第 8 条;修订 ADR-0020 第 4 条):一个记录文件就是一段。

extension SessionJournal {
    /// 主 Agent 链上这次不能删的文件段(会话 id)。只删序号前缀,清理前后折叠出的模型视图逐条相同(`LedgerFolding` 的不变式)。
    ///
    /// `load` 读到了链头(没压缩成功过,或下界就在第一段):
    /// 1. 从最旧的段起逐个判,同时满足三条才可删:30 天没再写过(修改时间早于 `cutoff`)、段里没有任何仍在模型视图里的条目、
    ///    不是最新一段;遇到第一个不能删的就停,得可删前缀 [0, k)。旧格式的段若分不到账序号(对不上号),保守地停在它这里。
    /// 2. 保留下界(`retentionFloor`:视图下界,并上视图下界之后的回复引用到的最小序号;单次计算)落在前缀里,
    ///    就把 k 缩到含它的那段——视图下界之后的回复都能逐字复原,更早的只剩检查点。
    /// 3. 第 k 段若是同一次运行里压缩换出来的,k 再往前挪到这次运行的第一段(那次运行的旁注要看全)。
    ///
    /// `load` 只读了要用的段(读到保留下界为止):读了的段都留;更早没读的段里既没有视图条目、也没有被保留下界内的回复
    /// 引用的条目,从最旧起按 30 天删,遇到第一个不满 30 天的就停。
    ///
    /// 一直不再压缩,保留尾部所在的旧段就一直在,这是有意的。
    /// 「删前先对一遍记忆、缺的存档先补」在 `prune` 里、按这里算出的可删段做(`ensureArchived`)。
    func protectedAgentSegments(cutoff: Date, load: MainLedgerSegments?) -> Set<String> {
        guard let load else { return [] }
        let chain = load.segments
        let fm = FileManager.default
        func isOld(_ id: String) -> Bool {
            let modified = (try? fm.attributesOfItem(atPath: fileURL(for: id).path))?[.modificationDate] as? Date
            return modified.map { $0 < cutoff } ?? false
        }
        guard load.olderHead == nil else {
            let older = Array(olderSegmentIDs(from: load.olderHead).reversed())  // 从旧到新
            let firstKept = older.firstIndex { !isOld($0) } ?? older.endIndex
            return Set(chain.map(\.id) + older[firstKept...])
        }
        let rebuilt = Self.rebuild(chain)
        let inView = Set(rebuilt.conversation.modelViewSeqs)
        var firstKept = chain.count - 1  // 最新一段永远留
        for (index, segment) in chain.enumerated().dropLast() {
            let unnumbered = rebuilt.seqsByFile[index].isEmpty && segment.ledger.isEmpty && !segment.legacyItems.isEmpty
            if unnumbered || !isOld(segment.id) || rebuilt.seqsByFile[index].contains(where: inView.contains) {
                firstKept = index
                break
            }
        }
        if let viewFloor = rebuilt.conversation.viewFloorSeq {
            let floor = Self.retentionFloor(viewFloor: viewFloor, entries: rebuilt.conversation.entries)
            if let owner = rebuilt.seqsByFile.lastIndex(where: { ($0.first ?? .max) <= floor }) {
                firstKept = min(firstKept, owner)
            }
        }
        // 留下的第一段若是同一次运行里压缩换出来的,往前留到这次运行的第一段:「未处理」的旁注要看全(与重启读段一致)
        while firstKept > 0, chain[firstKept].continuesSameRun { firstKept -= 1 }
        return Set(chain[firstKept...].map(\.id))
    }
}
