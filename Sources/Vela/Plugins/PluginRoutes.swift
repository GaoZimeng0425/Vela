import EventCore

/// 插件在事件表里的那几行(ADR-0045、插件设计 d.4)。装了的插件合起来是一个节点 `plugin`,是哪个插件写在事件类型里:
/// `plugin.<插件>` 外面来了什么事,`action.<插件>.<动作>` 要它做一件事,
/// `outcome.failed | answered | completed.<插件>.<动作>` 结果(completed 不写去处,只记录)。
/// 出厂表带着这几行;routes.json 完全没提插件时由初始化迁移与设置页「补齐」整份写进去,提了一个字就照写的来。
enum PluginRoutes {
    static let nodeID = "plugin"
    private static let events = "plugin.*"
    private static let actions = "action.*"
    /// 要叫醒发起方的两类结果
    private static let results = ["outcome.failed.*", "outcome.answered.*"]
    private static let prefixes = ["plugin.", "action.", "outcome."]

    static func completing(_ table: RouteTable) -> RouteTable {
        mentions(table) ? table : adding(to: table)
    }

    /// 表里有插件节点,或有这三个前缀的路由
    private static func mentions(_ table: RouteTable) -> Bool {
        table.nodes[nodeID] != nil || table.routes.contains { route in prefixes.contains { route.from.hasPrefix($0) } }
    }

    /// 干活 Agent = 逐字吃 `task.<自己>` 的节点(与可派类型同一个认法);表里没有主 Agent 就原样返回,由校验规则报
    static func adding(to table: RouteTable) -> RouteTable {
        let main = TaskRouteRules.mainNodeID
        guard table.nodes[main] != nil else { return table }
        let workers = table.nodes.keys.sorted().filter { $0 != main && table.nodes[$0]?.consumes.contains("task.\($0)") == true }
        var nodes = table.nodes
        nodes[nodeID] = NodeDeclaration(consumes: [actions], produces: [events, "outcome.completed.*"] + results)
        for (id, consumed) in [(main, [events] + results)] + workers.map({ ($0, results) }) {
            let declared = table.nodes[id] ?? NodeDeclaration()
            nodes[id] = NodeDeclaration(consumes: declared.consumes + consumed, produces: declared.produces + [actions])
        }
        let routes = [Route(from: events, to: main), Route(from: actions, to: nodeID)]
            + results.flatMap { type in ([main] + workers).map { Route(from: type, to: $0) } }
        return RouteTable(nodes: nodes, routes: table.routes + routes)
    }
}
