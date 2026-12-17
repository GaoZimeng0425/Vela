import EventCore
import Foundation
import Session

/// 运行中重新加载干活 Agent(/reload,ADR-0031):换 profile、节点与路由,不重启 app
extension AgentAssembly {
    /// 一次换干活 Agent 换了什么
    struct WorkerSwap: Equatable {
        /// 现在认得的全部干活 Agent 类型
        var kinds: [String]
        /// 新加的、去掉的
        var added: [String]
        var removed: [String]
        /// 配置里没了、但还有任务排队或在跑:这次先留着(旧配置),跑完后下次重新加载再去掉。
        /// 立刻去掉的话,它交回的结果没有路由声明会被 hub 拒收,看板上的卡就停在半路
        var kept: [String]
    }

    /// 换成 `runners` 这一批干活 Agent。在跑的任务握着开工时的那份(旧配置跑完),排队的与之后来的用新的。
    /// `installRoutes`:按全部类型换默认路由表与校验规则并装进 hub,交回装好的表(主 Agent 能派的活按它算)。
    ///
    /// 先后顺序保证任何时刻投到的事件都有人接、交回的事件都有声明:先换池子、接新节点 → 装新表 → 换主 Agent 能派的活 →
    /// 最后断开已去掉的节点。去掉的类型先从主 Agent 能派的活里拿掉,装表前就不再往那里派
    func replaceWorkers(_ runners: [WorkerAgentRunner],
                        installRoutes: @MainActor ([String]) async -> RouteTable) async -> WorkerSwap {
        let oldKinds = Set(workers.map(\.profile.id))
        let newKinds = Set(runners.map(\.profile.id))
        let kept = oldKinds.subtracting(newKinds).filter { pool?.hasWork(kind: $0) == true }
        let all = runners + workers.filter { kept.contains($0.profile.id) }
        let allKinds = Set(all.map(\.profile.id))
        let removed = oldKinds.subtracting(allKinds)
        workers = all
        pool?.replaceRunners(all)
        tools.replaceKinds(dispatchable(in: await hub.routes, kinds: allKinds))
        if let pool {
            for kind in allKinds.subtracting(oldKinds).sorted() { await hub.connect(WorkerAgentNode(id: kind, pool: pool)) }
        }
        let table = await installRoutes(all.map(\.profile.id))
        tools.replaceKinds(dispatchable(in: table, kinds: allKinds))
        if pool != nil {
            for kind in removed.sorted() { await hub.disconnect(kind) }
        }
        return WorkerSwap(kinds: allKinds.sorted(), added: allKinds.subtracting(oldKinds).sorted(), removed: removed.sorted(),
                          kept: kept.sorted())
    }

    /// 主 Agent 能派的活:表里吃 task.<自己> 的干活 Agent(同 mainTools 的判定),带各自的一句话说明
    private func dispatchable(in table: RouteTable, kinds: Set<String>) -> [(id: String, summary: String)] {
        BuiltinRoutes.routeRules(for: .empty, workers: Array(kinds)).dispatchableKinds(in: table).map { kind in
            (id: kind, summary: workers.first { $0.profile.id == kind }?.profile.summary ?? kind)
        }
    }
}
