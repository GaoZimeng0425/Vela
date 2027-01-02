import EventCore
import Foundation
import Session

/// 入口配置(triggers.json)与路由表(routes.json)的重载放在同一条串行队列上(8a 评审定的接线约定):
/// - 读入口配置:新配置要当前路由表接得住才采用(整体不采用,2026-12-14 拍板);采用了就按新的入口清单换路由校验规则。
/// - 读路由表:按当前入口清单校验;新表被采用后再读一次入口配置——此前因「接不住」没采用的那份,也许现在接得住了。
/// - 「接不住」的提示只留最近一次的:之后采用了、或文件因别的原因没采用,都清掉。
/// 换规则时入口清单用 `triggers.current` 现取,不拿回调里带来的那份。装进 hub 由调用方按返回后的 `routes.current` 做。
/// 队列用入口配置加载器的那条(它的 reload 断言在这条队列上);监视器的动静经 `reloadIfChanged` 按两个文件的指纹判断真变了才重读。
/// 各方法内部 queue.sync:不在主线程上调——唯一的例外是启动时的首次 `reloadRoutes`(见 TriggerSources)。
final class TriggerRouteReloader: @unchecked Sendable {
    /// 一次重载的结果:哪边重读了就带哪边(路由表换了规则时带的是换规则那次的结果)
    struct Outcome: Sendable, Equatable {
        let routes: RouteTableLoad?
        let triggers: TriggerConfigLoad?
    }

    let routes: RouteTableLoader
    let triggers: TriggerConfigLoader
    /// app 认得的全部干活 Agent 类型:换路由校验规则时要用(内建的加用户定义的,ADR-0016 第 1 条)。
    /// 运行中重新加载会换(replaceWorkers),只在 queue 上读写
    private var kinds: [String]
    /// 配置文件写错、没读进来的干活 Agent(只在 queue 上读写)
    private var dormant: Set<String>
    /// 干活 Agent 增减时改 routes.json(nil = 不改,测试直接构造)
    private let sync: RouteSync?
    private let queue: DispatchQueue
    /// 只在 queue 上读写
    private var unrouted: [String] = []
    /// 两个文件上次读时的指纹(只在 queue 上读写;nil = 还没读过)
    private var seen: (routes: ConfigFileFingerprint, triggers: ConfigFileFingerprint)?

    /// 入口配置加载器没给队列(测试直接构造)时自建一条
    init(routes: RouteTableLoader, triggers: TriggerConfigLoader, workerKinds: [String] = BuiltinRoutes.workerKinds,
         sync: RouteSync? = nil) {
        self.routes = routes
        self.triggers = triggers
        self.kinds = workerKinds
        self.sync = sync
        self.dormant = sync?.dormant(workerKinds) ?? []
        self.queue = triggers.queue ?? DispatchQueue(label: "vela.triggers.reload")
    }

    /// 组装根用:入口配置加载器与重载共用一条新队列
    static func make(routes: RouteTableLoader, triggersURL: URL,
                     workerKinds: [String] = BuiltinRoutes.workerKinds, sync: RouteSync? = nil) -> TriggerRouteReloader {
        // 设置页保存时写到一半被杀留下的临时文件(`.triggers.json.<UUID>.tmp`,里面有密钥)启动时清掉(ADR-0035)
        RegularFile.removeLeftovers(of: triggersURL)
        return TriggerRouteReloader(routes: routes,
                                    triggers: TriggerConfigLoader(url: triggersURL,
                                                                  queue: DispatchQueue(label: "vela.triggers.reload")),
                                    workerKinds: workerKinds, sync: sync)
    }

    /// 设置页改路由表(ADR-0064 决定 10):现读文件、改、过一遍现在的规则、写、重读,都在重载队列上。
    /// `change` 拿到 nil = 文件不存在;改完没变就不写。读不出的不改——改的会是一份看不见的内容
    func editRoutes(_ change: (RouteTable?, TaskRouteRules) -> RouteTable?) -> Result<Outcome, ConfigFileSaveError> {
        queue.sync {
            if case .failure(let error) = writeRoutes(change) { return .failure(error) }
            markSeen()
            return .success(reloadRoutesOnQueue())
        }
    }

    /// 在 queue 上调用:现读、改、过规则、写。写了就交回改之前的表,没什么要改是 nil
    private func writeRoutes(_ change: (RouteTable?, TaskRouteRules) -> RouteTable?) -> Result<RouteTable?, ConfigFileSaveError> {
        guard let url = routes.userTableURL else { return .failure(.unwritable("没有路由表文件")) }
        do {
            let table = HomeSeed.exists(url) ? try JSONDecoder().decode(RouteTable.self, from: Data(contentsOf: url)) : nil
            guard let next = change(table, rules), next != table else { return .success(nil) }
            let errors = routes.problems(with: next).filter { $0.severity == .error }
            guard errors.isEmpty else { return .failure(.refused(errors.map(\.message))) }
            try RouteFile.write(next, to: url)
            return .success(table)
        } catch {
            return .failure(.unwritable("\(routes.userTableName) 没改成:\(error.localizedDescription)"))
        }
    }

    /// 定时表单「由谁跑」下拉要的两样
    func scheduleRunners() -> ScheduleRunners {
        queue.sync {
            let table = routes.current
            return ScheduleRunners(choices: ScheduleRunners.choices(in: table, rules: rules),
                                   current: RouteEdits.scheduleRunners(in: table))
        }
    }

    /// 新建的定时归主 Agent:手改文件删掉、改名的定时留下的同名精确路由不沿用
    func freshAssignment(for request: ScheduleRequest) -> ScheduleAssignment? {
        guard case .create(let item) = request, !triggers.current.schedules.contains(where: { $0.name == item.name }),
              scheduleRunners().current[item.name] != nil else { return nil }
        return ScheduleAssignment(name: item.name, runner: AgentProfile.mainID)
    }

    /// 定时与 Webhook 事件里,指给没读进来的身份的那几条
    func orphanedEntryRoutes(in table: RouteTable) -> [Route] {
        let prefixes = [TriggerConfig.scheduleEntry, TriggerConfig.webhookEntry].map { "\($0)." }
        return queue.sync {
            table.routes.filter { route in dormant.contains(route.to) && prefixes.contains { route.from.hasPrefix($0) } }
        }
    }

    /// 在 queue 上调用:现在的规则
    private var rules: TaskRouteRules {
        BuiltinRoutes.routeRules(for: triggers.current, workers: kinds, dormant: dormant)
    }

    /// 现在校验路由表用的规则
    var routeRules: TaskRouteRules { queue.sync { rules } }

    /// 设置页保存入口配置(ADR-0035):先看当前路由表接不接得住这份新配置——接不住就不写,问题带回去
    /// (写下去也只是整份不采用);接得住才写文件,写完立刻按「triggers.json 变了」重读。
    /// 重读前先记指纹:随后监视器那一下动静看出没变,不会再读一遍、再报一次。
    /// `assigning`:顺带把这条定时指给谁写进 routes.json(先写它,写不成整次不存);
    /// 这次存盘里没了的定时项,路由一起摘掉
    func save(_ config: TriggerConfig, assigning assignment: ScheduleAssignment? = nil) -> Result<Outcome, TriggerConfigSaveError> {
        queue.sync {
            let gaps = config.routeGaps(in: routes.current, tableName: routes.userTableName)
            guard gaps.isEmpty else { return .failure(.refused(gaps)) }
            let before = Set(triggers.current.schedules.map(\.name))
            var previous: RouteTable?
            if let assignment {
                switch assign(assignment, for: config) {
                case .success(let table): previous = table
                case .failure(let error): return .failure(.refused(error.texts))
                }
            }
            do {
                try triggers.save(config)
            } catch {
                restore(previous)
                return .failure(error as? TriggerConfigSaveError ?? .unwritable(error.localizedDescription))
            }
            markSeen()
            let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
            let dropped = triggerLoad.origin == .previous ? nil : drop(before.subtracting(triggerLoad.config.schedules.map(\.name)))
            let assigned = previous == nil ? nil : routes.lastLoad
            return .success(Outcome(routes: dropped ?? ruleLoad ?? assigned, triggers: triggerLoad))
        }
    }

    /// 在 queue 上调用:写进这条定时的精确路由并重读,交回改之前的表(本来就是这样是 nil)
    private func assign(_ assignment: ScheduleAssignment, for config: TriggerConfig) -> Result<RouteTable?, ConfigFileSaveError> {
        // 配置本身写不下去的(名字不合格之类)不动路由,让下面的写盘去报
        guard TriggerConfig.fileProblems(config).isEmpty else { return .success(nil) }
        guard routes.userTableURL.map(HomeSeed.exists) == true else {
            return .failure(.unwritable("\(routes.userTableName) 不存在,改不了由谁跑"))
        }
        let result = writeRoutes { table, _ in table.map { RouteEdits.assigning(assignment, in: $0) } }
        if case .success(.some) = result { routes.reload() }
        return result
    }

    /// 在 queue 上调用:定时项没写成,路由也退回去
    private func restore(_ table: RouteTable?) {
        guard let table, let url = routes.userTableURL else { return }
        do {
            try RouteFile.write(table, to: url)
            routes.reload()
        } catch {
            DebugLog.write("routes.json 没退回去:\(error)")
        }
    }

    /// 在 queue 上调用:摘掉没了的定时项的路由。摘了就交回重读的结果;改不成只记日志(定时已经存好了)
    private func drop(_ names: Set<String>) -> RouteTableLoad? {
        guard !names.isEmpty else { return nil }
        switch writeRoutes({ table, _ in table.map { RouteEdits.removingSchedules(names, from: $0) } }) {
        case .success(.some):
            markSeen()
            return routes.reload()
        case .success(nil):
            return nil
        case .failure(let error):
            DebugLog.write("已删定时的路由没摘掉:\(error.texts.joined(separator: " "))")
            return nil
        }
    }

    /// 最近一次新入口配置因路由表接不住而没采用的提示;没有就是空
    var unroutedProblems: [String] { queue.sync { unrouted } }

    /// 启动时与 routes.json 变了:先读路由表,被采用了再读入口配置
    @discardableResult
    func reloadRoutes() -> Outcome {
        queue.sync {
            markSeen()
            return reloadRoutesOnQueue()
        }
    }

    /// 监视器有动静:哪个文件的指纹真变了才重读(路由表变了走 reloadRoutes 的路,它会顺带重读入口配置);
    /// 都没变(同目录写日志库等)返回 nil
    func reloadIfChanged() -> Outcome? {
        queue.sync {
            let before = seen
            let now = markSeen()
            if before?.routes != now.routes { return reloadRoutesOnQueue() }
            guard before?.triggers != now.triggers else { return nil }
            let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
            return Outcome(routes: ruleLoad, triggers: triggerLoad)
        }
    }

    /// 要拿 triggers.json 此刻的内容改了写回去时用(存密钥):入口配置一定现读一遍,`triggers` 一定有,不看它的指纹——
    /// 路由表没被采用的那次重载不读入口配置,指纹却已经记下,手改过的内容会一直当「没变」,手里的还是上一份。
    /// routes.json 变了照旧先读它
    func reloadForRewrite() -> Outcome {
        queue.sync {
            let before = seen
            let now = markSeen()
            let routesFirst = before?.routes != now.routes ? reloadRoutesOnQueue() : nil
            if let routesFirst, routesFirst.triggers != nil { return routesFirst }
            let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
            return Outcome(routes: ruleLoad ?? routesFirst?.routes, triggers: triggerLoad)
        }
    }

    /// 在 queue 上调用:先记指纹再读,读的途中又改了,下一次动静照样看得出变了
    @discardableResult
    private func markSeen() -> (routes: ConfigFileFingerprint, triggers: ConfigFileFingerprint) {
        let now = (routes: ConfigFileFingerprint(routes.userTableURL), triggers: ConfigFileFingerprint(triggers.url))
        seen = now
        return now
    }

    /// 在 queue 上调用
    private func reloadRoutesOnQueue() -> Outcome {
        let routeLoad = routes.reload()
        // 表没采用(含停用):入口配置不读,免得对着空表把它整份判成「接不住」
        guard routeLoad.origin == .user else { return Outcome(routes: routeLoad, triggers: nil) }
        let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
        return Outcome(routes: ruleLoad ?? routeLoad, triggers: triggerLoad)
    }

    /// 现在认得的干活 Agent 类型
    var workerKinds: [String] { queue.sync { kinds } }

    /// 运行中重新加载了干活 Agent(ADR-0031):新加的、删掉的先写进 routes.json(RouteSync),按新的类型清单换校验规则、
    /// 重读路由表;被采用了再读一次入口配置(同 reloadRoutes:此前接不住的入口配置也许现在接得住了)
    @discardableResult
    func replaceWorkers(_ workerKinds: [String]) -> Outcome {
        queue.sync {
            kinds = workerKinds
            sync?.run(kinds: workerKinds)
            dormant = sync?.dormant(workerKinds) ?? []
            markSeen()
            let routeLoad = routes.replaceRules(rules.all)
            guard routeLoad.origin == .user else { return Outcome(routes: routeLoad, triggers: nil) }
            let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
            return Outcome(routes: ruleLoad ?? routeLoad, triggers: triggerLoad)
        }
    }

    /// triggers.json 变了
    @discardableResult
    func reloadTriggers() -> Outcome {
        queue.sync {
            markSeen()
            let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
            return Outcome(routes: ruleLoad, triggers: triggerLoad)
        }
    }

    /// 在 queue 上调用。入口配置变了才换规则(返回换规则那次的路由表结果)
    private func reloadTriggersOnQueue() -> (TriggerConfigLoad, RouteTableLoad?) {
        let before = triggers.current
        var gaps: [String] = []
        let load = triggers.reload { [routes] config in
            gaps = config.routeGaps(in: routes.current, tableName: routes.userTableName)
            return gaps
        }
        unrouted = gaps
        guard triggers.current != before else { return (load, nil) }
        return (load, routes.replaceRules(rules.all))
    }
}
