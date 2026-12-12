import EventCore

/// app 内建的默认路由表(ADR-0023 第 8 条):~/.vela/routes.json 不存在或校验不过时用它。
/// 现在只有任务看板一个业务节点(ADR-0024 第 6 节第 5 步);主 Agent、干活 Agent 随第 6 步加进来。
///
/// 风险:用户表存在就整份替换这份表(不逐条合并)。用户表漏了 board 或 app 的声明与路由,看板就收不到任务事件、
/// 补发的失败事件也会被 hub 拒收;这一步不拦,由第 6 步加的 app 校验规则兜(ADR-0024 4.5 第 7 条:
/// 任务事件都要到看板),加载时不满足就换回这份默认表并提示。
enum BuiltinRoutes {
    /// 组装根自己作为事件来源时的 id:补发「进程重启」的失败事件(ADR-0024 4.6 第 6 条)。
    /// 声明在 nodes 里是为了过加载校验的「每条路由的 from 至少有一个节点产出」——没有它,task.* → board 这条
    /// 在第 6 步之前没有任何产出方,默认表自己就过不了校验;同时 hub 收它交来的 task.failed 时也按这份声明核对。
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
