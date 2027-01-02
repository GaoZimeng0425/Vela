import AgentCore
import Foundation
import Session

/// 请求尾部现画的 `<vela:todos>`(ADR-0052 第 9 条):照在途任务 `<vela:tasks>` 那一段的做法,每步现画、不进历史、
/// 不占压缩预算。只列今天到期与已过期的,过期的排最前,最多 10 行(编号、标题、到期);没有就不带这一段
struct TodoTailContext: RuntimeContextProviding {
    let store: any TodoStoring
    var now: @Sendable () -> Date = { Date() }
    var calendar: Calendar = .autoupdatingCurrent

    /// 最多列几条
    static let listLimit = 10

    func render() async -> String {
        let time = now()
        let calendar = calendar
        let picked = store.read().items
            .filter { !$0.isDone && $0.due.map { calendar.startOfDay(for: $0) <= calendar.startOfDay(for: time) } == true }
            .sorted { a, b in
                switch (TodoTools.overdue(a, now: time, calendar: calendar), TodoTools.overdue(b, now: time, calendar: calendar)) {
                case (true, false): return true
                case (false, true): return false
                default:
                    switch (a.due ?? .distantFuture, b.due ?? .distantFuture) {
                    case let (aDue, bDue) where aDue != bDue: return aDue < bDue
                    default: return a.id < b.id // 同一天到期按编号,顺序稳定
                    }
                }
            }
        guard !picked.isEmpty else { return "" }
        let lines = picked.prefix(Self.listLimit).map { item -> String in
            let due = item.due!
            let phrase = TodoTools.overdue(item, now: time, calendar: calendar)
                ? "已过期"
                : TodoDue.describe(due, hasTime: item.dueHasTime, now: time, calendar: calendar)
            return "\(item.number) \(Self.clean(item.title)) \(phrase)"
        }
        return (["<vela:todos>"] + lines + ["</vela:todos>"]).joined(separator: "\n")
    }

    /// 标题进状态块:换行压成空格、去掉尖括号(不让标题冒充块的边界),截到 60 字
    static func clean(_ title: String) -> String {
        String(title.map { $0.isNewline ? " " : $0 }.filter { $0 != "<" && $0 != ">" }.prefix(60))
    }
}

/// 几个状态块按序拼成一份,空的不占行(请求尾部要多块时用)
struct JoinedRuntimeContext: RuntimeContextProviding {
    let parts: [any RuntimeContextProviding]

    func render() async -> String {
        var blocks: [String] = []
        for part in parts {
            let rendered = await part.render()
            if !rendered.isEmpty { blocks.append(rendered) }
        }
        return blocks.joined(separator: "\n")
    }
}
