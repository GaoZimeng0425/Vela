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
    static func list(_ tasks: [ChatFeed.TaskEntry]) -> (active: [ChatFeed.TaskEntry], finished: [ChatFeed.TaskEntry]) {
        let active = tasks.filter { !$0.stage.isFinished }.sorted { newer($0.dispatchedAt, $1.dispatchedAt, $0, $1) }
        let finished = tasks.filter(\.stage.isFinished)
            .sorted { newer($0.endedAt ?? $0.dispatchedAt, $1.endedAt ?? $1.dispatchedAt, $0, $1) }
        return (active, Array(finished.prefix(finishedLimit)))
    }

    /// 分列:看板的六列依次排开;每列里新的在上,已结束的三列合起来最多 `finishedLimit` 张
    static func columns(_ tasks: [ChatFeed.TaskEntry]) -> [(stage: ChatFeed.TaskEntry.Stage, tasks: [ChatFeed.TaskEntry])] {
        let (active, finished) = list(tasks)
        let shown = active + finished
        return columnOrder.map { stage in (stage, shown.filter { $0.stage == stage }) }
    }

    static let columnOrder: [ChatFeed.TaskEntry.Stage] = [.dispatched, .running, .awaitingApproval, .completed, .failed, .stopped]

    /// 浮窗:该开着的任务——没结束、用户也没关掉它那扇的;已经开着的结束了也留着(让人看到结局),直到用户关掉
    static func floatingIDs(_ tasks: [ChatFeed.TaskEntry], open: Set<String>, dismissed: Set<String>) -> Set<String> {
        var ids = Set(tasks.filter { !$0.stage.isFinished }.map(\.taskID)).subtracting(dismissed)
        ids.formUnion(open.intersection(Set(tasks.map(\.taskID))).subtracting(dismissed))
        return ids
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
