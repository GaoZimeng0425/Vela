import EventCore
import Session

/// 一条定时指给谁跑(ADR-0064 决定 12)
struct ScheduleAssignment: Sendable, Equatable {
    let name: String
    /// 干活 Agent 的 id,或主 Agent 的
    let runner: String
}

/// 定时表单「由谁跑」下拉要的两样
struct ScheduleRunners: Sendable, Equatable {
    /// 除主 Agent 外能选的
    var choices: [String] = []
    /// 定时名字 → 表里已经指给了谁;没列的归主 Agent
    var current: [String: String] = [:]

    /// 下拉里能选的:能派的干活 Agent,不算外部 agent(直通过去缺它们必填的 folder)
    static func choices(in table: RouteTable, rules: TaskRouteRules) -> [String] {
        let external = Set(AgentProfile.externalWorkers.map(\.id))
        return rules.dispatchableKinds(in: table).filter { !external.contains($0) }
    }
}

extension RouteEdits {
    private static let schedulePrefix = "schedule."

    /// 由谁跑就是 routes.json 里的一条精确路由 `schedule.名字 → 身份`(看板那种旁听的不算)。
    /// 手写了几条的几个都写出来(下拉里照样是一项,不动就都留着);只指给主 Agent 的不列
    static func scheduleRunners(in table: RouteTable) -> [String: String] {
        let exact = table.routes.filter {
            $0.from.hasPrefix(schedulePrefix) && !$0.from.hasSuffix(".*") && $0.to != TaskRouteRules.boardNodeID
        }
        return Dictionary(grouping: exact) { String($0.from.dropFirst(schedulePrefix.count)) }.compactMapValues { routes in
            var seen: Set<String> = []
            let targets = routes.map(\.to).filter { seen.insert($0).inserted }
            return targets == [TaskRouteRules.mainNodeID] ? nil : targets.joined(separator: "、")
        }
    }

    /// 换掉这条定时的精确路由;指给主 Agent 就是不写(通配的 schedule.* 本来就送它)。
    /// 路由的目标得声明吃这类事件(通用校验),接手的节点补上这一句,交出去的节点摘掉
    static func assigning(_ assignment: ScheduleAssignment, in table: RouteTable) -> RouteTable {
        let type = schedulePrefix + assignment.name
        let main = TaskRouteRules.mainNodeID
        let replaced = table.routes.filter { $0.from == type && $0.to != TaskRouteRules.boardNodeID }
        let others = table.routes.filter { $0.from != type || $0.to == TaskRouteRules.boardNodeID }
        var nodes = table.nodes
        for id in replaced.map(\.to) where id != main {
            guard let node = nodes[id] else { continue }
            nodes[id] = NodeDeclaration(consumes: node.consumes.filter { $0 != type }, produces: node.produces)
        }
        guard assignment.runner != main else { return RouteTable(nodes: nodes, routes: others) }
        if let node = nodes[assignment.runner], !node.consumes.contains(type), !node.consumes.contains(schedulePrefix + "*") {
            nodes[assignment.runner] = NodeDeclaration(consumes: node.consumes + [type], produces: node.produces)
        }
        return RouteTable(nodes: nodes, routes: others + [Route(from: type, to: assignment.runner)])
    }

    /// 定时项没了(删了、改了名):它们的精确路由一起摘掉
    static func removingSchedules(_ names: Set<String>, from table: RouteTable) -> RouteTable {
        names.reduce(table) { assigning(ScheduleAssignment(name: $1, runner: TaskRouteRules.mainNodeID), in: $0) }
    }
}
