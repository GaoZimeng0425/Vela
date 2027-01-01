import EventCore
import Session
import TaskBoard

/// app 内建的默认路由表(ADR-0023 第 8 条):~/.vela/routes.json 不存在或校验不过时用它。
/// 形状照 ADR-0024 4.5 第 6 条:语音、打字两个入口 → 主 Agent;主 Agent 派活 / 捎话 / 停止 → 各干活 Agent;
/// 任务事件全部到看板;结果三类回主 Agent。干活 Agent 一种一个节点,取自内建 profile(AgentProfile.builtinWorkers)。
/// Webhook、定时两个入口(第 6 节第 8 步)默认先问主 Agent:webhook.* / schedule.* → main;要直通干活 Agent 写用户表。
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
    /// 内建的干活 Agent 类型(= 节点 id)。用户在 ~/.vela/agents 里还可以定义新的(ADR-0016 第 1 条):
    /// 组装根启动时把全部类型交给 `startup(workers:)`(默认表与校验规则一起出)和入口重载器,这里只管内建的
    static let workerKinds = AgentProfile.builtinWorkers.map(\.id)

    /// app 配置的入口与各自产出的事件类型(规则 4 按这份清单查,不按表里写了的节点查):
    /// 语音、打字,加上入口配置里每个 webhook、定时项(没有配置时两个入口各自一类也不产出)
    static func entryTypes(for triggers: TriggerConfig) -> [String: [String]] {
        [voiceEntry: ["input.utterance"], keyboardEntry: ["input.typed"]].merging(triggers.entryTypes) { $1 }
    }

    /// 没有入口配置时的清单
    static let entries = entryTypes(for: .empty)

    /// 任务协议的校验规则(交给路由表加载器);入口配置变了要换一份(RouteTableLoader.replaceRules)。
    /// `workers`:app 认得的全部干活 Agent 类型,内建的加用户定义的
    static func routeRules(for triggers: TriggerConfig, workers: [String] = workerKinds) -> TaskRouteRules {
        TaskRouteRules(workerKinds: Set(workers), entries: entryTypes(for: triggers), appSource: appSource)
    }

    /// 没有入口配置时的规则
    static let taskRules = routeRules(for: .empty)

    /// 没有用户表时的默认表:按 `workers`(全部干活 Agent 类型)建,每种一个节点、三条路由
    static func defaultTable(workers: [String] = workerKinds) -> RouteTable {
        DreamRoutes.adding(to: ScheduleRoutes.adding(to: PluginRoutes.adding(to: taskTable(workers: workers))))
    }

    /// 默认表里任务与入口那部分,还没有插件与定时的几行
    static func taskTable(workers: [String]) -> RouteTable {
        let mainNotice = "task.\(TaskEventType.mainKind).notice"
        // 干活 Agent 之间、干活 Agent 给主 Agent 的捎话
        let peerNotices = workers.map { "task.\($0).notice" } + [mainNotice]
        // 干活 Agent 也派活、停任务(ADR-0044):捎话那几类已在 peerNotices 里
        let dispatches = workers.flatMap { ["task.\($0)", "task.\($0).stop"] }
        let results = TaskRouteRules.resultTypes
        var nodes: [String: NodeDeclaration] = [
            voiceEntry: NodeDeclaration(produces: ["input.utterance"]),
            keyboardEntry: NodeDeclaration(produces: ["input.typed"]),
            TriggerConfig.webhookEntry: NodeDeclaration(produces: ["webhook.*"]),
            TriggerConfig.scheduleEntry: NodeDeclaration(produces: ["schedule.*"]),
            TaskRouteRules.mainNodeID: NodeDeclaration(
                consumes: TaskRouteRules.mainConsumes + [mainNotice],
                produces: workers.flatMap(TaskRouteRules.taskTypes(of:))),
            TaskBoardNode.nodeID: NodeDeclaration(consumes: ["task.*"]),
            appSource: NodeDeclaration(produces: ["task.failed"]),
        ]
        var routes = [
            Route(from: "input.*", to: TaskRouteRules.mainNodeID),
            Route(from: "webhook.*", to: TaskRouteRules.mainNodeID),
            Route(from: "schedule.*", to: TaskRouteRules.mainNodeID),
            // 干活 Agent 给主 Agent 捎话(ADR-0043);不进 mainConsumes:用户的表没写也照样有效
            Route(from: mainNotice, to: TaskRouteRules.mainNodeID),
        ]
        for kind in workers {
            nodes[kind] = NodeDeclaration(consumes: TaskRouteRules.taskTypes(of: kind) + results,
                                          produces: TaskRouteRules.workerProduces + peerNotices + dispatches)
            // 干活 Agent 接活、捎话、停止
            routes += TaskRouteRules.taskTypes(of: kind).map { Route(from: $0, to: kind) }
            // 结果三类每个干活 Agent 都收得到,按收件的任务认领(ADR-0044)
            routes += results.map { Route(from: $0, to: kind) }
        }
        routes += [
            // 看板收全部任务事件(通配跨段):建卡、走列、添经手
            Route(from: "task.*", to: TaskBoardNode.nodeID),
            // 结果回主 Agent(原因是「已停止」的失败,主 Agent 的适配器不进排队格,ADR-0024 4.4 第 6 条)
            Route(from: "task.completed", to: TaskRouteRules.mainNodeID),
            Route(from: "task.failed", to: TaskRouteRules.mainNodeID),
            Route(from: "task.undelivered", to: TaskRouteRules.mainNodeID),
        ]
        return RouteTable(nodes: nodes, routes: routes)
    }

    /// 只有内建干活 Agent 的默认表
    static let table: RouteTable = defaultTable()

    /// 启动时交给路由表加载器的两样:没有用户表时用的默认表,与校验它的规则
    struct Startup {
        let table: RouteTable
        let rules: [RouteRule]
    }

    /// 默认表与校验它的规则要按同一份 agent 类型清单建:表里有用户定义的 agent、规则却不认它,启动就报一串假错误,
    /// 用户写的 routes.json 引用它也收不进来。所以从这一个入口一起出,组装根不要分别去拿
    static func startup(workers: [String]) -> Startup {
        Startup(table: defaultTable(workers: workers), rules: routeRules(for: .empty, workers: workers).all)
    }
}
