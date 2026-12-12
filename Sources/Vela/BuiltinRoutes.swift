import EventCore

/// app 内建的默认路由表(ADR-0023 第 8 条):~/.vela/routes.json 不存在或校验不过时用它。
/// 现在只有任务看板一个业务节点(ADR-0024 第 6 节第 5 步);主 Agent、干活 Agent 随第 6 步加进来。
enum BuiltinRoutes {
    /// 组装根自己作为事件来源时的 id:补发「进程重启」的失败事件(ADR-0024 4.6 第 6 条)。
    /// 声明在表里,hub 才认它交来的 task.failed 在声明之内,也让 task.* 这条路由有产出方。
    static let appSource = "app"

    static let table = RouteTable(
        nodes: [
            TaskBoardNode.nodeID: NodeDeclaration(consumes: ["task.*"]),
            appSource: NodeDeclaration(produces: ["task.failed"]),
        ],
        routes: [
            // 看板收全部任务事件(通配跨段):建卡、走列、添经手(ADR-0024 4.5 第 6 条)
            Route(from: "task.*", to: TaskBoardNode.nodeID),
        ]
    )
}
