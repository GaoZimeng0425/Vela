import Foundation
import AgentCore

extension SessionJournal {
    /// 一次干活 Agent 运行的各步工具结果,按执行先后(ADR-0024 4.6 第 8 条:步骤明细以会话记录为准,卡上只留一句话)。
    /// 第 n 项对应任务卡上第 n 步(每步完成时干活 Agent 发一条进度、账上追加一条工具结果,两边一一对应)。
    /// 只取原样追加的条目,压缩改写过的不算;文件读不出时抛错。
    public func taskRunStepResults(_ id: String) throws -> [ToolResult] {
        try Self.readLines(fileURL(for: id)).compactMap { line in
            guard case .item(let record) = line.entry, record.mark == nil,
                  case .toolResult(_, _, let result) = record.item else { return nil }
            return result
        }
    }
}
