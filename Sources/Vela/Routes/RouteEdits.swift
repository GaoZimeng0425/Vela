import EventCore

/// 对 routes.json 内容的改写(ADR-0064 决定 5、9),都是纯函数:初始化迁移、加减干活 Agent、设置页的按钮共用
enum RouteEdits {
    /// 系统自带的几类路由,表里完全没提到的补上;提了一个字就照写的来。顺序固定:外部 agent → 插件 → 定时请求 → 梦境
    static func completingSystem(_ table: RouteTable) -> RouteTable {
        let agents = PluginRoutes.completing(ExternalAgentRoutes.completing(table))
        return DreamRoutes.completing(ScheduleRoutes.completing(agents))
    }

    /// 表里一个字都没提到的干活 Agent:没有节点、没有路由
    static func unmentioned(_ ids: [String], in table: RouteTable) -> [String] {
        ids.filter { id in
            table.nodes[id] == nil && !table.routes.contains { $0.to == id || belongs($0.from, to: [id]) }
        }
    }

    /// 给表里加上这几种干活 Agent:各自的节点与路由,别的节点补上派给它、给它捎话要声明的产出。
    /// 只用于 `unmentioned` 的;表里没有主 Agent 就原样返回,由校验规则报
    static func adding(_ ids: [String], to table: RouteTable) -> RouteTable {
        let main = TaskRouteRules.mainNodeID
        guard table.nodes[main] != nil, !ids.isEmpty else { return table }
        let present = table.nodes.keys.sorted().filter { $0 != main && table.nodes[$0]?.consumes.contains("task.\($0)") == true }
        var fresh = BuiltinRoutes.taskTable(workers: present + ids)
        if table.nodes[PluginRoutes.nodeID] != nil { fresh = PluginRoutes.adding(to: fresh) }
        var nodes = table.nodes
        for (id, node) in table.nodes {
            let sent = (fresh.nodes[id]?.produces ?? []).filter { belongs($0, to: ids) && !node.produces.contains($0) }
            nodes[id] = NodeDeclaration(consumes: node.consumes, produces: node.produces + sent)
        }
        for id in ids { nodes[id] = fresh.nodes[id] }
        return RouteTable(nodes: nodes, routes: table.routes + fresh.routes.filter { ids.contains($0.to) })
    }

    /// 摘掉这几个节点:节点本身、指向它或只为它的路由、别的节点里关于它的任务类型声明
    static func removing(_ ids: Set<String>, from table: RouteTable) -> RouteTable {
        let ids = Array(ids)
        let kept = table.nodes.filter { !ids.contains($0.key) }.mapValues { node in
            NodeDeclaration(consumes: node.consumes.filter { !belongs($0, to: ids) },
                            produces: node.produces.filter { !belongs($0, to: ids) })
        }
        return RouteTable(nodes: kept, routes: table.routes.filter { route in
            !ids.contains(route.to) && !belongs(route.from, to: ids) && !ids.contains(route.source ?? "")
        })
    }

    /// `task.<id>` 与它下面的捎话、停止
    private static func belongs(_ type: String, to ids: [String]) -> Bool {
        ids.contains { type == "task.\($0)" || type.hasPrefix("task.\($0).") }
    }
}
