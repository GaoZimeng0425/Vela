import Foundation
import AgentCore

// 主 Agent 记录的分段清理(ADR-0024 4.8 第 8 条;修订 ADR-0020 第 4 条):一个记录文件就是一段。

extension SessionJournal {
    /// 主 Agent 链上这次不能删的文件段(会话 id)。从最旧的段起逐个判,同时满足三条才可删:
    /// 30 天没再写过(修改时间早于 `cutoff`)、段里没有任何仍在模型视图里的条目、不是最新一段;
    /// 遇到第一个不能删的就停,它和它之后的都保留——只删序号前缀,清理前后折叠出的模型视图逐条相同
    /// (见 `LedgerFolding` 的不变式)。一直不再压缩,保留尾部所在的旧段就一直在,这是有意的。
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
        return Set(chain[firstKept...].map(\.id))
    }
}
