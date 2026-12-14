import Foundation
import AgentCore

extension SessionJournal {
    /// 干活 Agent 某一步的工具结果全文(ADR-0024 4.6 第 8 条:步骤明细以会话记录为准,卡上只留一句话)。
    /// 按调用 id 对:卡上每一步带着它的调用 id(一回复多调用时只执行第一个,其余补「未执行」结果但不算一步,按序号对会错位)。
    /// 只取原样追加的条目,压缩改写过的不算;只解码含这个调用 id 的行。id 不是会话记录 id 的写法、文件读不出时抛错;没有这一步返回 nil。
    public func taskRunStepResult(_ id: String, callID: String) throws -> ToolResult? {
        guard Self.isWellFormedID(id) else { throw MalformedJournalID(id: id) }
        let text = try String(contentsOf: fileURL(for: id), encoding: .utf8)
        // 查找串与写记录用同一种编码(不转义斜杠),id 里带 / 也对得上
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let needle = try String(decoding: encoder.encode(callID), as: UTF8.self)
        let decoder = JSONDecoder()
        for raw in text.split(separator: "\n") where raw.contains(needle) {
            guard let line = try? decoder.decode(JournalLine.self, from: Data(raw.utf8)),
                  case .item(let record) = line.entry, record.mark == nil,
                  case .toolResult(let resultCallID, _, let result) = record.item, resultCallID == callID else { continue }
            return result
        }
        return nil
    }

    /// 会话记录 id 的写法(`makeID`):UTC「yyyyMMdd-HHmmss」+「-」+ 6 位小写十六进制。读文件前先核对,外来的 id 拼不出别的路径。
    /// 按 UTF-8 字节核对:按字符比会让「数字 + 组合附加符」这类字符落进 "0"..."9" 的区间
    public static func isWellFormedID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 22, bytes[8] == UInt8(ascii: "-"), bytes[15] == UInt8(ascii: "-") else { return false }
        let digit = { (byte: UInt8) in (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
        let lowerHex = { (byte: UInt8) in digit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) }
        return bytes[0..<8].allSatisfy(digit) && bytes[9..<15].allSatisfy(digit) && bytes[16..<22].allSatisfy(lowerHex)
    }
}

/// 会话记录 id 不是 `SessionJournal.makeID` 的写法
public struct MalformedJournalID: Error, Equatable {
    public let id: String
}
