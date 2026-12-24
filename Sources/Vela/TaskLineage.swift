import Session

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
