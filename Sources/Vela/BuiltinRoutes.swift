import EventCore

/// app 内建的默认路由表(ADR-0023 第 8 条):~/.vela/routes.json 不存在或校验不过时用它。
/// 形状照 ADR-0024 4.5 第 6 条:语音、打字两个入口 → 主 Agent;主 Agent 派活 / 捎话 / 停止 → 干活 Agent;
/// 任务事件全部到看板;结果三类回主 Agent。webhook、定时的入口与路由随 ADR-0024 第 6 节第 8 步加。
///
/// 用户表存在就整份替换这份表(不逐条合并);用户表不满足任务协议的规则(TaskRouteRules)就不采用,
/// 沿用上一份有效的表并提示(启动时即这份默认表)。
enum BuiltinRoutes {
    /// 组装根自己作为事件来源时的 id:补发「进程重启」的失败事件(ADR-0024 4.6 第 6 条)。
    /// 声明它的产出,hub 收它交来的 task.failed 时按这份声明核对
    static let appSource = "app"
    /// 语音、打字两个入口在配置里的 id(ADR-0023 第 9 节第 3 条)
    static let voiceEntry = "voice"
    static let keyboardEntry = "keyboard"
    /// 内建的干活 Agent 类型:先只有「电脑操作」一种(ADR-0024 第 8 节)
    static let desktopKind = "desktop"

    /// app 配置的入口与各自产出的事件类型(规则 4 按这份清单查,不按表里写了的节点查)
    static let entries: [String: [String]] = [
        voiceEntry: ["input.utterance"],
        keyboardEntry: ["input.typed"],
    ]

    /// 任务协议的校验规则(交给路由表加载器)
    static let taskRules = TaskRouteRules(workerKinds: [desktopKind], entries: entries, appSource: appSource)

    static let table = RouteTable(
        nodes: [
            voiceEntry: NodeDeclaration(produces: ["input.utterance"]),
            keyboardEntry: NodeDeclaration(produces: ["input.typed"]),
            TaskRouteRules.mainNodeID: NodeDeclaration(
                consumes: TaskRouteRules.mainConsumes,
                produces: TaskRouteRules.taskTypes(of: desktopKind)),
            desktopKind: NodeDeclaration(
                consumes: TaskRouteRules.taskTypes(of: desktopKind),
                produces: TaskRouteRules.workerProduces),
            TaskBoardNode.nodeID: NodeDeclaration(consumes: ["task.*"]),
            appSource: NodeDeclaration(produces: ["task.failed"]),
        ],
        routes: [
            Route(from: "input.*", to: TaskRouteRules.mainNodeID),
            // 干活 Agent 接活、捎话、停止
            Route(from: "task.\(desktopKind)", to: desktopKind),
            Route(from: "task.\(desktopKind).notice", to: desktopKind),
            Route(from: "task.\(desktopKind).stop", to: desktopKind),
            // 看板收全部任务事件(通配跨段):建卡、走列、添经手
            Route(from: "task.*", to: TaskBoardNode.nodeID),
            // 结果回主 Agent(原因是「已停止」的失败,主 Agent 的适配器不进排队格,ADR-0024 4.4 第 6 条)
            Route(from: "task.completed", to: TaskRouteRules.mainNodeID),
            Route(from: "task.failed", to: TaskRouteRules.mainNodeID),
            Route(from: "task.undelivered", to: TaskRouteRules.mainNodeID),
        ]
    )
}
