import Session

/// 最近一次现推的家谱:任务没变就不重算(对话窗口流式输出时刷新很密),对话窗口与面板各扇窗共用一份。
/// 没改过的字典比较只认同一块存储,不逐张比
@MainActor
final class TaskLineageCache {
    static let shared = TaskLineageCache()
    private var last: (tasks: [String: ChatFeed.TaskEntry], lineage: TaskLineage)?
    /// 现推过几次(单测看)
    private(set) var builds = 0
    /// 各张卡要写的那几句,跟家谱一起作废
    private var kinships: [String: TaskKinship] = [:]

    func kinship(_ taskID: String, in tasks: [String: ChatFeed.TaskEntry]) -> TaskKinship {
        let lineage = lineage(of: tasks)
        if let known = kinships[taskID] { return known }
        let kinship = TaskKinship(taskID, in: lineage)
        kinships[taskID] = kinship
        return kinship
    }

    func lineage(of tasks: [String: ChatFeed.TaskEntry]) -> TaskLineage {
        if let last, last.tasks == tasks { return last.lineage }
        let lineage = TaskLineage(tasks)
        last = (tasks, lineage)
        builds += 1
        kinships = [:]
        return lineage
    }
}

/// 任务的家谱(ADR-0044):谁派了谁。只做计算,由看板上各张卡的「派它的任务号」现推,不另存;
/// Mac 的卡与将来给手机的数据共用。上级不在手上的当没有;记号成环的走到转回来为止。
struct TaskLineage {
    private let entries: [String: ChatFeed.TaskEntry]
    /// 派活方 → 直接下级,按派出先后
    private let childIDs: [String: [String]]

    init(_ entries: [String: ChatFeed.TaskEntry]) {
        self.entries = entries
        let ordered = entries.values.sorted {
            ($0.dispatchedAt ?? .infinity, $0.taskID) < ($1.dispatchedAt ?? .infinity, $1.taskID)
        }
        childIDs = ordered.reduce(into: [:]) { result, entry in
            if let parent = entry.dispatchedBy, parent != entry.taskID { result[parent, default: []].append(entry.taskID) }
        }
    }

    func entry(_ taskID: String) -> ChatFeed.TaskEntry? { entries[taskID] }

    func parent(of taskID: String) -> ChatFeed.TaskEntry? {
        entries[taskID]?.dispatchedBy.flatMap { $0 == taskID ? nil : entries[$0] }
    }

    func children(of taskID: String) -> [ChatFeed.TaskEntry] {
        childIDs[taskID, default: []].compactMap { entries[$0] }
    }

    /// 整棵(不含自己):先直接下级、再往下一层
    func descendants(of taskID: String) -> [ChatFeed.TaskEntry] {
        var seen: Set<String> = [taskID]
        var found: [ChatFeed.TaskEntry] = []
        var frontier = [taskID]
        while !frontier.isEmpty {
            let next = frontier.flatMap { children(of: $0) }.filter { seen.insert($0.taskID).inserted }
            found += next
            frontier = next.map(\.taskID)
        }
        return found
    }

    /// 整棵里还没结束的,按派出先后
    func unfinishedDescendants(of taskID: String) -> [ChatFeed.TaskEntry] {
        descendants(of: taskID).filter { !$0.stage.isFinished }
            .sorted { ($0.dispatchedAt ?? .infinity, $0.taskID) < ($1.dispatchedAt ?? .infinity, $1.taskID) }
    }

    /// 沿派活链最上面那件(主 Agent 派的那件);没有上级就是自己
    func topmost(of taskID: String) -> String {
        var seen: Set<String> = [taskID]
        var current = taskID
        while let up = parent(of: current)?.taskID, seen.insert(up).inserted { current = up }
        return current
    }

    /// 在等的是哪几件:还没结束的直接下级。没在等为 nil;在等、但都回来了是空的
    func awaited(by taskID: String) -> [ChatFeed.TaskEntry]? {
        guard entries[taskID]?.isWaiting == true else { return nil }
        return children(of: taskID).filter { !$0.stage.isFinished }
    }
}
