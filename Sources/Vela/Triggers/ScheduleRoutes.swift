import EventCore

/// 定时请求在事件表里的那几行(ADR-0046):主 Agent 发 `scheduling.create | edit | delete` 给定时节点,
/// 没做成的 `scheduling.failed` 回主 Agent。出厂表带着;routes.json 完全没提 `scheduling.` 时由初始化迁移与设置页「补齐」写进去,
/// 提了就照用户写的来(同插件,`PluginRoutes`)。
enum ScheduleRoutes {
    private static let requests = [ScheduleRequest.createType, ScheduleRequest.editType, ScheduleRequest.deleteType]
    private static let prefix = "scheduling."

    static func completing(_ table: RouteTable) -> RouteTable {
        mentions(table) ? table : adding(to: table)
    }

    private static func mentions(_ table: RouteTable) -> Bool {
        table.routes.contains { $0.from.hasPrefix(prefix) }
            || table.nodes.values.contains { ($0.consumes + $0.produces).contains { $0.hasPrefix(prefix) } }
    }

    /// 表里没有主 Agent 就原样返回,由校验规则报
    static func adding(to table: RouteTable) -> RouteTable {
        let main = TaskRouteRules.mainNodeID
        let schedule = TriggerConfig.scheduleEntry
        guard let mainNode = table.nodes[main] else { return table }
        let node = table.nodes[schedule] ?? NodeDeclaration()
        var nodes = table.nodes
        nodes[schedule] = NodeDeclaration(consumes: node.consumes + requests, produces: node.produces + [ScheduleRequest.failedType])
        nodes[main] = NodeDeclaration(consumes: mainNode.consumes + [ScheduleRequest.failedType], produces: mainNode.produces + requests)
        let routes = requests.map { Route(from: $0, to: schedule) } + [Route(from: ScheduleRequest.failedType, to: main)]
        return RouteTable(nodes: nodes, routes: table.routes + routes)
    }
}
