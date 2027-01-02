import EventCore

/// 梦境在 EventHub 上的节点(ADR-0068 第 6 条):只收到点的 `dream.due`。做完才算接走,做到一半退出的下次启动接着来
struct DreamNode: EventNode {
    static let nodeID = "dream"
    static let dueType = "dream.due"

    var id: String { Self.nodeID }
    let run: @Sendable () async -> Void

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws { await run() }
}

/// 梦境在事件表里的那一行:定时节点发 `dream.due` 给它。出厂表带着;routes.json 没提时由初始化迁移与设置页「补齐」写进去(同 `ScheduleRoutes`)
enum DreamRoutes {
    static func completing(_ table: RouteTable) -> RouteTable {
        let mentioned = table.nodes[DreamNode.nodeID] != nil || table.routes.contains { $0.from == DreamNode.dueType }
        return mentioned ? table : adding(to: table)
    }

    static func adding(to table: RouteTable) -> RouteTable {
        // 用户自己的 agent 先占了这个名字:不动它,梦境那一件到点没人接
        guard table.nodes[DreamNode.nodeID] == nil else { return table }
        let schedule = table.nodes[TriggerConfig.scheduleEntry] ?? NodeDeclaration()
        var nodes = table.nodes
        nodes[TriggerConfig.scheduleEntry] = NodeDeclaration(consumes: schedule.consumes, produces: schedule.produces + [DreamNode.dueType])
        nodes[DreamNode.nodeID] = NodeDeclaration(consumes: [DreamNode.dueType])
        return RouteTable(nodes: nodes, routes: table.routes + [Route(from: DreamNode.dueType, to: DreamNode.nodeID)])
    }
}
