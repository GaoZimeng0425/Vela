import EventCore
import Session
import TaskBoard

/// 任务协议对路由表的校验规则(ADR-0024 4.5 第 7 条):EventCore 不认识任务,这些规则由 app 交给加载器。
/// routes.json 不满足任一条就不采用:沿用上一份有效的表,启动时没有上一份就停用并提示(ADR-0064 决定 4)。
///
/// 规则:
/// 1. 表里的每个节点 app 都认得:主 Agent、看板、组装根、入口,或一种干活 Agent(内建 profile 的类型)——拼错的节点过不了;
/// 2. 主 Agent 的 consumes 固定含 input.*、webhook.*、schedule.* 与结果三类(4.5 第 6 条);
/// 3. 每个干活 Agent 的任务、捎话、停止三类事件都有路由投到它;
/// 4. app 配置的每个入口都在表里声明了它产出的每类事件,且每类都有路由(按 app 的入口清单查,不按表里写了的节点查);
/// 5. 结果三类都投到主 Agent;任务事件都投到看板;
/// 6. 干活 Agent 的类型不得占用系统保留的后缀(progress、completed……);
/// 7. 各发出方的 produces 声明了它要发的类型(hub 按 declares 拒收未声明的产出,拒收只记日志,不校验就会静默丢事件):
///    主 Agent 对每种能派的活声明任务、捎话、停止三类;每个干活 Agent 声明进度与结果三类;组装根在表里时声明 task.failed。
///    判定与 hub 同一套(`RouteTable.declares(node:produces:)`)。
/// 8. 直通(4.10 第 6 条):有 webhook.* / schedule.* / plugin.* 路由投到的干活 Agent,要逐字吃 task.<自己>、声明产出 task.<自己>,
///    且它交回的 task.<自己> 有路由回到它自己与看板——它把入口事件包成这条任务事件交回,缺一样就到点只记一笔日志。
struct TaskRouteRules: Sendable {
    /// 主 Agent、看板在配置里的 id(ADR-0023 第 9 节第 3 条)。主 Agent 的 id 就是它那份配置的 id(ADR-0037)
    static let mainNodeID = AgentProfile.mainID
    /// 任务事件里程序写的编号,事件库抹密钥时放过(ADR-0043):捎话与没送到的发送方 `by`。
    /// 只认 task.*:这类事件只有本应用的节点发得出,外来正文进不来
    static let programFields = [ProgramField(type: "task.*", field: "by"), ProgramField(type: "task.*", field: "to"),
                                ProgramField(type: "task.*", field: "toKind"),
                                // 这件活来自哪条待办的编号(ADR-0056 第 9 条):抹坏了交接找不回待办
                                ProgramField(type: "task.*", field: "todo"),
                                // 插件动作的发起人与结果的收件人(任务号):抹坏了结果找不回家。这两类只有本应用的节点发得出
                                ProgramField(type: "action.*", field: "by"), ProgramField(type: "outcome.*", field: "to"),
                                // 用户附件的路径与名字:抹坏了工具就打不开文件。`input.*` 只收语音、键盘两个入口,外来正文进不来
                                ProgramField(type: "input.typed", field: "attachments")]
    static let boardNodeID = "board"
    /// 主 Agent 固定接收的类型(4.5 第 6 条):带通配的三类入口 + 结果三类
    static let mainConsumes = ["input.*", "webhook.*", "schedule.*", "task.completed", "task.failed", "task.undelivered"]
    /// 结果三类(4.5 第 7 条):都要回主 Agent
    static let resultTypes = ["task.completed", "task.failed", "task.undelivered"]
    /// 干活 Agent 产出的类型(进度 + 结果三类)
    static let workerProduces = ["task.progress"] + resultTypes

    /// app 认得的干活 Agent 类型(内建 profile;一个类型就是路由表里的一个节点 id)
    let workerKinds: Set<String>
    /// app 配置的入口:入口 id → 它产出的事件类型(语音、打字,以及入口配置里的每个 webhook、定时)
    let entries: [String: [String]]
    /// 组装根作为事件来源的 id(补发「进程重启」的失败事件)
    let appSource: String
    /// 有配置文件但没读进来的干活 Agent:节点照认(一份写错的文件不连累整张表),派不到
    var dormant: Set<String> = []

    /// 交给加载器的规则
    var all: [RouteRule] {
        let rules = self
        return [
            { rules.unknownNodes($0) },
            { rules.mainDeclaration($0) },
            { rules.workerRoutes($0) },
            { rules.entryRoutes($0) },
            { rules.resultRoutes($0) },
            { rules.boardRoutes($0) },
            { rules.reservedKinds($0) },
            { rules.producesDeclarations($0) },
            { rules.directWorkerProduces($0) },
        ]
    }

    // MARK: - 能派的类型

    /// 能派的类型(4.5 第 7 条第一道):app 认得的干活 Agent(`workerKinds`)里,consumes 逐字写着 task.<自己的 id> 的节点;
    /// 通配不算,保留后缀不算,看板、主 Agent 等写了 task.<id> 也不算活。
    /// 这份清单写进派活的工具定义;派活先核对类型在清单里。按 id 排序,结果稳定。
    func dispatchableKinds(in table: RouteTable) -> [String] {
        table.nodes.keys.sorted().filter { id in
            workerKinds.contains(id)
                && !TaskEventType.reservedSuffixes.contains(id)
                && table.nodes[id]?.consumes.contains("task.\(id)") == true
        }
    }

    /// 一种活的三类事件:任务、捎话、停止
    static func taskTypes(of kind: String) -> [String] {
        ["task.\(kind)", "task.\(kind).notice", "task.\(kind).stop"]
    }

    // MARK: - 规则

    /// 表里写着、app 不认得的节点
    func strangers(in table: RouteTable) -> [String] {
        let known = workerKinds.union(entries.keys).union(dormant)
            .union([Self.mainNodeID, Self.boardNodeID, PluginRoutes.nodeID, DreamNode.nodeID, appSource])
        return Set(table.nodes.keys).union(table.routes.map(\.to)).subtracting(known).sorted()
    }

    /// 规则 1:表里的节点 app 都认得
    func unknownNodes(_ table: RouteTable) -> [EventCoreProblem] {
        strangers(in: table).map { id in
            .error("节点 \(id) app 不认得:只能是 \(Self.mainNodeID)、\(Self.boardNodeID)、入口(\(entries.keys.sorted().joined(separator: "、")))"
                + "或一种干活 Agent(\(workerKinds.sorted().joined(separator: "、"))),检查是不是拼错了")
        }
    }

    /// 规则 2:主 Agent 声明了,且固定接收的类型都在它的 consumes 里
    func mainDeclaration(_ table: RouteTable) -> [EventCoreProblem] {
        guard let main = table.nodes[Self.mainNodeID] else {
            return [.error("路由表里没有主 Agent(\(Self.mainNodeID))节点")]
        }
        return Self.mainConsumes.filter { type in !main.consumes.contains(type) }.map { type in
            .error("主 Agent(\(Self.mainNodeID))的 consumes 要逐字写上「\(type)」")
        }
    }

    /// 规则 3:每个干活 Agent 的任务、捎话、停止都有路由投到它(主 Agent 发的)
    func workerRoutes(_ table: RouteTable) -> [EventCoreProblem] {
        dispatchableKinds(in: table).flatMap { kind in
            Self.taskTypes(of: kind).filter { type in
                !table.targets(forType: type, source: Self.mainNodeID).contains(kind)
            }.map { type in
                .error("干活 Agent \(kind) 收不到「\(type)」:缺一条 \(type) → \(kind) 的路由")
            }
        }
    }

    /// 规则 4:每个入口在表里声明了产出,且产出的每类事件都有去处
    func entryRoutes(_ table: RouteTable) -> [EventCoreProblem] {
        entryGaps(table).map { gap in
            switch gap.missing {
            case .declaration: .error("入口 \(gap.entry) 没有在 nodes 里声明产出「\(gap.type)」")
            case .route: .error("入口 \(gap.entry) 产出的「\(gap.type)」没有路由,到了只会记一笔日志,谁也不会处理")
            }
        }
    }

    /// 入口产出缺的东西(规则 4 的判定;入口配置的「接不接得住」也用它,只换提示的说法)
    struct EntryGap: Equatable {
        enum Missing: Equatable {
            /// 入口节点没在 nodes 里声明产出这类
            case declaration
            /// 这类没有路由
            case route
        }

        let entry: String
        let type: String
        let missing: Missing
    }

    /// 按入口 id、再按清单里的先后;同一类先报声明、再报路由
    func entryGaps(_ table: RouteTable) -> [EntryGap] {
        entries.keys.sorted().flatMap { id in
            (entries[id] ?? []).flatMap { type -> [EntryGap] in
                var gaps: [EntryGap] = []
                if table.declares(node: id, produces: type) != true { gaps.append(EntryGap(entry: id, type: type, missing: .declaration)) }
                if table.targets(forType: type, source: id).isEmpty { gaps.append(EntryGap(entry: id, type: type, missing: .route)) }
                return gaps
            }
        }
    }

    /// 规则 5 前半:结果三类(各干活 Agent 发的,以及组装根补发的失败)都投到主 Agent
    func resultRoutes(_ table: RouteTable) -> [EventCoreProblem] {
        resultSenders(table).flatMap { sender, types in
            types.filter { !table.targets(forType: $0, source: sender).contains(Self.mainNodeID) }.map { type in
                .error("\(sender) 发的「\(type)」回不到主 Agent:缺一条 \(type) → \(Self.mainNodeID) 的路由")
            }
        }
    }

    /// 规则 5 后半:任务事件都投到看板
    func boardRoutes(_ table: RouteTable) -> [EventCoreProblem] {
        var expected: [(sender: String, type: String)] = []
        for kind in dispatchableKinds(in: table) {
            expected += Self.taskTypes(of: kind).map { (Self.mainNodeID, $0) }
            expected += Self.workerProduces.map { (kind, $0) }
        }
        expected.append((appSource, "task.failed"))
        let missing = expected.filter { !table.targets(forType: $0.type, source: $0.sender).contains(Self.boardNodeID) }
        var seen = Set<String>()
        return missing.map(\.type).filter { seen.insert($0).inserted }.map { type in
            .error("任务事件「\(type)」到不了看板:缺一条 task.* → \(Self.boardNodeID) 的路由")
        }
    }

    /// 规则 6:干活 Agent 的类型不得占用保留后缀(否则会和 task.progress 这类撞名)
    func reservedKinds(_ table: RouteTable) -> [EventCoreProblem] {
        let reserved = TaskEventType.reservedSuffixes
        let claimed = table.nodes.keys.filter { id in
            reserved.contains(id) && table.nodes[id]?.consumes.contains("task.\(id)") == true
        }
        return Set(claimed).union(workerKinds.intersection(reserved)).sorted().map { kind in
            .error("干活 Agent 的类型不能叫 \(kind):progress、completed、failed、notice、stop、undelivered 留给系统")
        }
    }

    /// 规则 7:各发出方在 produces 里声明了要发的类型(主 Agent 的三类、干活 Agent 的四类、组装根的 task.failed)
    func producesDeclarations(_ table: RouteTable) -> [EventCoreProblem] {
        let kinds = dispatchableKinds(in: table)
        var expected: [(sender: String, types: [String])] = [(Self.mainNodeID, kinds.flatMap(Self.taskTypes(of:)))]
        expected += kinds.map { ($0, Self.workerProduces) }
        if table.nodes[appSource] != nil { expected.append((appSource, ["task.failed"])) }
        return expected.flatMap { sender, types in
            types.filter { table.nodes[sender] != nil && table.declares(node: sender, produces: $0) != true }.map { type in
                .error("\(sender) 的 produces 没有声明「\(type)」:hub 会拒收它发的这类事件(只记一笔日志)")
            }
        }
    }

    /// 规则 8:收直通入口事件的干活 Agent 能把入口事件包成任务事件并接回来(4.10 第 6 条)——
    /// 逐字声明吃 task.<自己>(否则不在可派类型里,规则 3、5 都不查它)、声明产出 task.<自己>(否则 hub 拒收),
    /// 它自己交回的 task.<自己> 有路由回到它自己(才会开工)、也到看板(才会建卡)。缺哪样报哪样。
    func directWorkerProduces(_ table: RouteTable) -> [EventCoreProblem] {
        // 类型模式要么精确、要么「前缀.*」,与 webhook.* / schedule.* 有交集就是以这两个前缀开头
        let direct = table.routes.filter { route in
            workerKinds.contains(route.to) && ["webhook.", "schedule.", "plugin."].contains { route.from.hasPrefix($0) }
        }
        return Set(direct.map(\.to)).sorted().flatMap { kind -> [EventCoreProblem] in
            guard let node = table.nodes[kind] else { return [] } // 未声明的节点由通用校验报
            let type = "task.\(kind)"
            let plugin = direct.contains { $0.to == kind && $0.from.hasPrefix("plugin.") }
            let lead = "干活 Agent \(kind) 有\(plugin ? "插件" : " webhook / 定时")直通给它"
            var problems: [EventCoreProblem] = []
            if !node.consumes.contains(type) {
                problems.append(.error("\(lead),但 consumes 没有逐字写「\(type)」:它包出来的任务没人接"))
            }
            if table.declares(node: kind, produces: type) != true {
                problems.append(.error("\(lead),但 produces 没有声明「\(type)」:它包出来的任务事件会被 hub 拒收"))
            }
            let targets = table.targets(forType: type, source: kind)
            if !targets.contains(kind) {
                problems.append(.error("\(lead),但它交回的「\(type)」回不到它自己:缺一条 \(type) → \(kind) 的路由"))
            }
            if !targets.contains(Self.boardNodeID) {
                problems.append(.error("\(lead),但它交回的「\(type)」到不了看板:缺一条 task.* → \(Self.boardNodeID) 的路由"))
            }
            return problems
        }
    }

    /// 结果事件的发出方与各自发的类型:每个干活 Agent 发三类,组装根补发 task.failed
    private func resultSenders(_ table: RouteTable) -> [(String, [String])] {
        dispatchableKinds(in: table).map { ($0, Self.resultTypes) } + [(appSource, ["task.failed"])]
    }
}
