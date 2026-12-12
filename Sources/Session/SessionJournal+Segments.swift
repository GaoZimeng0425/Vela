import Foundation
import AgentCore

// 主 Agent 记录的分段清理(ADR-0024 4.8 第 8 条;修订 ADR-0020 第 4 条):一个记录文件就是一段。

extension SessionJournal {
    /// 主 Agent 链上这次不能删的文件段(会话 id)。两步:
    /// 1. 从最旧的段起逐个判,同时满足三条才可删:30 天没再写过(修改时间早于 `cutoff`)、段里没有任何仍在模型视图里的条目、
    ///    不是最新一段;遇到第一个不能删的就停,得可删前缀 [0, k)。只删序号前缀,清理前后折叠出的模型视图逐条相同
    ///    (见 `LedgerFolding` 的不变式)。
    /// 2. 保留下来的段 chain[k...] 里,模型回复的请求戳引用的最小序号(请求配置与发出的条目)若落在前缀里,
    ///    就把 k 缩到含它的那段,重复到不变——留下来的回复都能逐字复原。只算保留段的引用:和它一起被删的段里的引用不算,
    ///    所以前缀照样能删(下一次压缩把引用它的那段也盖住、那段也满 30 天,就一起删)。
    /// 一直不再压缩,保留尾部所在的旧段就一直在,这是有意的。
    /// 「删前先对一遍记忆、缺的存档先补」等记忆模块(第 6 节第 7 步)落地后接在这里之前。
    func protectedAgentSegments(cutoff: Date) -> Set<String> {
        guard let (_, chain) = mainAgentChain() else { return [] }
        let rebuilt = Self.rebuild(chain)
        let inView = Set(rebuilt.conversation.modelViewSeqs)
        let fm = FileManager.default
        var firstKept = chain.count - 1  // 最新一段永远留
        for (index, segment) in chain.enumerated().dropLast() {
            let modified = (try? fm.attributesOfItem(atPath: fileURL(for: segment.id).path))?[.modificationDate] as? Date
            let old = modified.map { $0 < cutoff } ?? false
            if !old || rebuilt.seqsByFile[index].contains(where: inView.contains) {
                firstKept = index
                break
            }
        }
        firstKept = Self.firstReferencedSegment(chain, seqsByFile: rebuilt.seqsByFile, from: firstKept)
        return Set(chain[firstKept...].map(\.id))
    }

    /// 保留段 chain[k...] 的请求戳引用到更早的段,就把 k 往前挪到那一段,直到不再变。
    static func firstReferencedSegment(_ chain: [ParsedSession], seqsByFile: [[Int]], from start: Int) -> Int {
        var kept = start
        while true {
            let referenced = chain[kept...].flatMap { segment in
                segment.ledger.compactMap(\.requestStamp).flatMap { [$0.requestSeq] + $0.sentSeqs }
            }
            guard let lowest = referenced.min(),
                  let owner = seqsByFile.lastIndex(where: { ($0.first ?? .max) <= lowest }),
                  owner < kept else { return kept }
            kept = owner
        }
    }
}
