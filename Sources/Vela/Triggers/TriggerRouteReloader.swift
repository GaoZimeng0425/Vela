import EventCore
import Foundation

/// 入口配置(triggers.json)与路由表(routes.json)的重载放在同一条串行队列上(8a 评审定的接线约定):
/// - 读入口配置:新配置要当前路由表接得住才采用(整体不采用,2026-12-14 拍板);采用了就按新的入口清单换路由校验规则。
/// - 读路由表:按当前入口清单校验;新表被采用后再读一次入口配置——此前因「接不住」没采用的那份,也许现在接得住了。
/// - 「接不住」的提示只留最近一次的:之后采用了、或文件因别的原因没采用,都清掉。
/// 换规则时入口清单用 `triggers.current` 现取,不拿回调里带来的那份。装进 hub 由调用方按返回后的 `routes.current` 做。
final class TriggerRouteReloader: @unchecked Sendable {
    /// 一次重载的结果:哪边重读了就带哪边(路由表换了规则时带的是换规则那次的结果)
    struct Outcome: Sendable, Equatable {
        let routes: RouteTableLoad?
        let triggers: TriggerConfigLoad?
    }

    let routes: RouteTableLoader
    let triggers: TriggerConfigLoader
    private let queue = DispatchQueue(label: "vela.triggers.reload")
    /// 只在 queue 上读写
    private var unrouted: [String] = []

    init(routes: RouteTableLoader, triggers: TriggerConfigLoader) {
        self.routes = routes
        self.triggers = triggers
    }

    /// 最近一次新入口配置因路由表接不住而没采用的提示;没有就是空
    var unroutedProblems: [String] { queue.sync { unrouted } }

    /// 启动时与 routes.json 变了:先读路由表,被采用了再读入口配置
    @discardableResult
    func reloadRoutes() -> Outcome {
        queue.sync {
            let routeLoad = routes.reload()
            guard routeLoad.origin != .previous else { return Outcome(routes: routeLoad, triggers: nil) }
            let (triggerLoad, ruleLoad) = reloadTriggersOnQueue()
            return Outcome(routes: ruleLoad ?? routeLoad, triggers: triggerLoad)
        }
    }

    /// triggers.json 变了
    @discardableResult
    func reloadTriggers() -> Outcome {
        queue.sync {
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
        let now = triggers.current
        guard now != before else { return (load, nil) }
        return (load, routes.replaceRules(BuiltinRoutes.routeRules(for: now).all))
    }
}
