import Foundation
import Session

/// 任务面板的三种显示样式(菜单栏「任务面板」里切换,记住上次选的)
enum TaskPanelStyle: String, CaseIterable, Sendable {
    /// 一扇窗口,在跑的排上面、已结束的收在下面
    case list
    /// 一件任务一扇小窗
    case floating
    /// 一扇窗口,按看板的列横排
    case columns

    var title: String {
        switch self {
        case .list: "列表"
        case .floating: "浮窗"
        case .columns: "分列"
        }
    }
}

/// 任务面板怎么排(纯函数,单测钉住)。数据就是消息列表里的任务卡(`ChatFeed.tasks`,跟看板走),不另存一份。
enum TaskPanelLayout {
    /// 已结束的最多摆几张(更早的在会话记录与记忆里)
    static let finishedLimit = 30

    /// 列表:没结束的按派出先后、新的在上;已结束的按结束时刻、新的在上,最多 `finishedLimit` 张
    /// (名下还有没做完的不受这个上限:「停掉这 N 件」在它卡上)
    static func list(_ tasks: [ChatFeed.TaskEntry]) -> (active: [ChatFeed.TaskEntry], finished: [ChatFeed.TaskEntry]) {
        let active = tasks.filter { !$0.stage.isFinished }.sorted { newer($0.dispatchedAt, $1.dispatchedAt, $0, $1) }
        let finished = tasks.filter(\.stage.isFinished)
            .sorted { newer($0.endedAt ?? $0.dispatchedAt, $1.endedAt ?? $1.dispatchedAt, $0, $1) }
        guard finished.count > finishedLimit else { return (active, finished) }
        let holding = ancestors(of: active, in: tasks)
        let older = finished.dropFirst(finishedLimit).filter { holding.contains($0.taskID) }
        return (active, finished.prefix(finishedLimit) + older)
    }

    /// 这几件的各级上级;记号成环走到见过的为止
    private static func ancestors(of entries: [ChatFeed.TaskEntry], in tasks: [ChatFeed.TaskEntry]) -> Set<String> {
        let parents = Dictionary(tasks.compactMap { entry in entry.dispatchedBy.map { (entry.taskID, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        var found: Set<String> = []
        for entry in entries {
            var next = parents[entry.taskID]
            while let id = next, found.insert(id).inserted { next = parents[id] }
        }
        return found
    }

    /// 分列:看板的六列依次排开;每列里新的在上,已结束的三列合起来最多 `finishedLimit` 张
    static func columns(_ tasks: [ChatFeed.TaskEntry]) -> [(stage: ChatFeed.TaskEntry.Stage, tasks: [ChatFeed.TaskEntry])] {
        let (active, finished) = list(tasks)
        let shown = active + finished
        return columnOrder.map { stage in (stage, shown.filter { $0.stage == stage }) }
    }

    static let columnOrder: [ChatFeed.TaskEntry.Stage] = [.dispatched, .running, .awaitingApproval, .completed, .failed, .stopped]

    /// 关掉过、而且还是关时那一轮的
    static func stillDismissed(_ dismissed: [String: Int], tasks: [String: ChatFeed.TaskEntry]) -> Set<String> {
        Set(dismissed.filter { tasks[$0.key]?.round == $0.value }.keys)
    }

    /// 浮窗:该开着的任务——没结束、用户也没关掉它那扇的;已经开着的结束了也留着(让人看到结局),直到用户关掉
    static func floatingIDs(_ tasks: [ChatFeed.TaskEntry], open: Set<String>, dismissed: Set<String>) -> Set<String> {
        var ids = Set(tasks.filter { !$0.stage.isFinished }.map(\.taskID)).subtracting(dismissed)
        ids.formUnion(open.intersection(Set(tasks.map(\.taskID))).subtracting(dismissed))
        return ids
    }

    /// 小窗的标题:任务说明的第一句;说明是空的写类型。全文悬停看
    static func title(_ entry: ChatFeed.TaskEntry) -> String {
        let text = entry.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = Array(text.prefix { !$0.isNewline })
        guard let end = line.indices.first(where: { endsSentence(line, at: $0) }) else {
            return line.isEmpty ? entry.kind ?? "任务" : String(line)
        }
        // 问号、叹号留着,句号、分号去掉
        return String(line[..<end]) + ("?!\u{FF1F}\u{FF01}".contains(line[end]) ? String(line[end]) : "")
    }

    /// 标题(放得下时)已经把说明写全了:除了末尾的标点,后面再没有别的话
    static func titleSaysAll(_ entry: ChatFeed.TaskEntry) -> Bool {
        let text = entry.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = title(entry)
        guard text.hasPrefix(title) else { return text.isEmpty }
        return text.dropFirst(title.count).allSatisfy { $0.isPunctuation || $0.isWhitespace }
    }

    /// 这个字是不是一句的末尾(前面得有字)。半角的点、问号、叹号还会出现在文件名、网址、序号里:后面是空白或中文才算,
    /// 「1.」这样的序号不算
    private static func endsSentence(_ line: [Character], at index: Int) -> Bool {
        guard index > 0 else { return false }
        let next = index + 1 < line.count ? line[index + 1] : " "
        switch line[index] {
        case "。", "\u{FF01}", "\u{FF1F}", "\u{FF1B}": return true // 全角的叹号、问号、分号
        case ".": return next.isWhitespace && !line[index - 1].isNumber
        case "!", "?", ";": return next.isWhitespace || !next.isASCII
        default: return false
        }
    }

    /// 小窗改成这么高之后摆在哪:上沿不动,往下长;会伸到屏幕底下的往上挪——最新一步在底下,伸出去就看不见了。
    /// 原本就有一截在屏幕外的是用户自己拖过去的,不管
    static func fitted(_ frame: NSRect, height: CGFloat, visible: NSRect?) -> NSRect {
        let bottom = frame.maxY - height
        let floor = visible.flatMap { frame.minY >= $0.minY ? $0.minY : nil } ?? bottom
        return NSRect(x: frame.minX, y: max(bottom, floor), width: frame.width, height: height)
    }

    /// a 比 b 新(时刻大的在前;没有时刻的排后;一样时按任务号,排序稳定)
    private static func newer(_ a: TimeInterval?, _ b: TimeInterval?, _ x: ChatFeed.TaskEntry, _ y: ChatFeed.TaskEntry) -> Bool {
        switch (a, b) {
        case let (a?, b?) where a != b: a > b
        case (.some, nil): true
        case (nil, .some): false
        default: x.taskID > y.taskID
        }
    }
}
