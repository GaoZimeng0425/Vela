import Foundation
import RemoteBridgeProto

/// 快照截取与翻页取页(纯函数,同一个走法):按「块」对齐取页——块的划分由适配器按 Mac 窗口同一份
/// 逻辑(`ChatTurns.blocks`)算好,交进来的是每块第一行的行号(`RemoteConversation.blockStarts`)。
/// 一页至少 `limit` 行,起点挪到那一块的开头,不把一轮切成两半;一轮本身就超过上限时按上限截断、
/// 截在更早的那一端(留下紧挨着起始行的那一段,更早的留给下一次往前翻)。
/// 每一行的分组字段一律是对完整可见列表算好的,截取只决定带哪些行、不改每行的分组——
/// 首份快照与翻页拼起来与整表一致。
public enum RemoteConversationPages {

    /// 一页的硬上限(契约:一轮本身就超过上限 500 时,按上限截断、截在更早的那一端)
    public static let cap = 500

    /// 一页(或首份快照带的那些行)
    public struct Page: Sendable, Equatable {
        /// 旧 → 新
        public var rows: [Vela_Remote_V1_Row]
        /// 前面还有没带的行(经 History 翻;翻到头是 false)
        public var more: Bool

        public init(rows: [Vela_Remote_V1_Row], more: Bool) {
            self.rows = rows
            self.more = more
        }
    }

    /// 往前翻页:`beforeID` 是手机最上面那行的行号,回它之前的行(旧 → 新)与 `more`。
    /// 行号不在列表里返回 nil(服务拿它回 cursor_expired)
    public static func page(before beforeID: Int64, limit: Int, rows: [Vela_Remote_V1_Row],
                            blockStarts: Set<Int64>) -> Page? {
        guard let end = rows.firstIndex(where: { $0.id == beforeID }) else { return nil }
        let (start, taken) = walkBack(in: rows, end: end, limit: limit, blockStarts: blockStarts)
        return Page(rows: Array(rows[start..<end]), more: start > 0 && taken > 0)
    }

    /// 首份快照带的行:完整可见列表的末尾至少 `limit` 行,起点挪到那一块的开头;一轮本身超过上限时
    /// 截在更早的那一端
    public static func snapshotPage(limit: Int, rows: [Vela_Remote_V1_Row],
                                    blockStarts: Set<Int64>) -> Page {
        let (start, taken) = walkBack(in: rows, end: rows.count, limit: limit, blockStarts: blockStarts)
        return Page(rows: Array(rows[start...]), more: start > 0 && taken > 0)
    }

    /// 从 `end` 往前走到一页的起点:起点落在一块的开头(或列表的开头);收满 `limit` 行且正好停在块首就停,
    /// 走到块首前收满的不停(收进的是整块,比 limit 多是正常的——「至少 limit 行,起点挪到那一块的开头」)。
    /// 收进的行数超过 ``cap``:一轮本身太长,按上限截断、截在更早的那一端,留下紧挨着 `end` 的 `cap` 行
    /// - Returns: (起点的下标, 收进的行数)
    static func walkBack(in rows: [Vela_Remote_V1_Row], end: Int, limit: Int,
                         blockStarts: Set<Int64>) -> (start: Int, taken: Int) {
        var start = end
        var taken = 0
        while start > 0 {
            let previousIsBlockStart = blockStarts.contains(rows[start - 1].id)
            start -= 1
            taken += 1
            if taken >= limit, previousIsBlockStart { break }
        }
        if taken > cap {
            start = end - cap
            taken = cap
        }
        return (start, taken)
    }
}
