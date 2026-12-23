import AgentCore
import Foundation

// 旧格式(ADR-0020)的会话记录,只读:给首次启动的旧记录转换用(`SessionUpgrade`),把盘上的旧文件读成账。
// 新的会话核心(ADR-0033)不再写这个格式,这里只搬了读法;写入、分段、清理、重启拼账都没搬。
// 只读转换前的会话目录(旧文件都在根下);转换完旧文件挪进 `pre-0033/`。

/// 旧格式的会话记录:`<directory>/<id>.jsonl` 一场一个文件(主 Agent 是一本长期会话分段记,一段一个文件,ADR-0024 4.8 第 8 条)
struct SessionJournal: Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func fileURL(for id: String) -> URL {
        directory.appendingPathComponent("\(id).jsonl")
    }

    // MARK: - 读回

    /// 读一场的全部行;坏行跳过。
    /// 容错解码:非法 UTF-8(如进程退出时尾部只写了半个字符)换成替换字符,只坏那一行,不让整份读不出。
    static func readLines(_ url: URL) throws -> [JournalLine] {
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(JournalLine.self, from: Data($0.utf8)) }
    }

    /// 会话记录 id 的写法(与 `AgentSessions.makeID` 相同):UTC「yyyyMMdd-HHmmss」+「-」+ 6 位小写十六进制。读文件前先核对,外来的 id 拼不出别的路径。
    /// 按 UTF-8 字节核对:按字符比会让「数字 + 组合附加符」这类字符落进 "0"..."9" 的区间
    static func isWellFormedID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 22, bytes[8] == UInt8(ascii: "-"), bytes[15] == UInt8(ascii: "-") else { return false }
        let digit = { (byte: UInt8) in (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
        let lowerHex = { (byte: UInt8) in digit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) }
        return bytes[0..<8].allSatisfy(digit) && bytes[9..<15].allSatisfy(digit) && bytes[16..<22].allSatisfy(lowerHex)
    }
}
