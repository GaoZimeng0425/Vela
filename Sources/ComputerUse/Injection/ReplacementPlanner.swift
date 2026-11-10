import Foundation

/// replaceSinceCapture 的删除方案(纯计算,单测直打)。
internal enum ReplacePlan: Equatable {
    /// 账目为零且无选区:直接当普通注入
    case insertOnly
    /// 有选区盖住部分结果:一次删除(选区整体)后写入终稿
    case replaceSelection(backspaces: Int)
    /// 末尾删除 count 个 UTF-16 字符后写入终稿
    case deleteTail(count: Int)
}

/// 删除区间计算 —— 选中长度/末尾删除策略:
/// 1. 自 capture 以来有注入且当前存在非空选区 → 按选区替换(事件兜底 = 1 次退格);
/// 2. 否则按账本(已注入 UTF-16 数)末尾删除,能读到当前值时做钳制(min),
///    读不到值(AX 不可读/无元素)时信任账本;
/// 3. 账目为零 → 仅插入。
internal enum ReplacementPlanner {
    static func plan(injectedUTF16Count: Int,
                     currentValue: String?,
                     selectedText: String?) -> ReplacePlan {
        guard injectedUTF16Count > 0 else { return .insertOnly }
        if let sel = selectedText, !sel.isEmpty {
            return .replaceSelection(backspaces: 1)
        }
        guard let value = currentValue else {
            return .deleteTail(count: injectedUTF16Count)
        }
        return .deleteTail(count: min(injectedUTF16Count, value.utf16.count))
    }
}
