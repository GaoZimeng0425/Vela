import EventCore
import Foundation
import Session

/// 运行中重新加载干活 Agent(/reload,ADR-0031):换 profile、节点与路由,不重启 app
extension AgentAssembly {
    /// 一次换干活 Agent 换了什么
    struct WorkerSwap: Equatable {
        /// 现在认得的全部干活 Agent 类型(含先留着的)
        var kinds: [String]
        /// 新加的、去掉的
        var added: [String]
        var removed: [String]
        /// 配置里没了、但还有任务没结束(见 hasWork):这次先留着(旧配置)接着收它的结果、捎话与停止,
        /// 但主 Agent 不再往那里派新活;跑完后下次重新加载再去掉。
        /// 立刻去掉的话,它交回的结果没有路由声明会被 hub 拒收,看板上的卡就停在半路
        var kept: [String]
    }

    /// 换成 `runners` 这一批干活 Agent。在跑的任务握着开工时的那份(旧配置跑完),排队的与之后来的用新的。
    /// `installRoutes`:按全部类型改 routes.json、换校验规则并装进 hub,交回装好的表(主 Agent 能派的活按它算)。
    ///
    /// 先后顺序保证任何时刻投到的事件都有人接、交回的事件都有声明:先换池子、接新节点 → 装新表 → 换主 Agent 能派的活 →
    /// 最后断开已去掉的节点。去掉的类型(包括先留着的)先从主 Agent 能派的活里拿掉,装表前就不再往那里派
    func replaceWorkers(_ runners: [any WorkerRunning],
                        installRoutes: @MainActor ([String]) async -> RouteTable) async -> WorkerSwap {
        // 先把要读 hub 的都取到手:下面从查「还有没有活」到换池子、换主 Agent 能派的活,一气做完、不再让出主线程
        let store = await hub.store
        let routes = await hub.routes
        let oldKinds = Set(workers.map(\.profile.id))
        let newKinds = Set(runners.map(\.profile.id))
        let kept = oldKinds.subtracting(newKinds).filter { hasWork(kind: $0, store: store) }
        let all = runners + workers.filter { kept.contains($0.profile.id) }
        let allKinds = Set(all.map(\.profile.id))
        let removed = oldKinds.subtracting(allKinds)
        workers = all
        retiredKinds = Set(kept)
        pool?.replaceRunners(all)
        tools.replaceKinds(dispatchable(in: routes, kinds: newKinds))
        if let pool {
            for kind in allKinds.subtracting(oldKinds).sorted() { await hub.connect(WorkerAgentNode(id: kind, pool: pool)) }
        }
        let table = await installRoutes(all.map(\.profile.id))
        tools.replaceKinds(dispatchable(in: table, kinds: newKinds))
        if pool != nil {
            for kind in removed.sorted() {
                await takeRemaining(kind, store: store)
                await hub.disconnect(kind)
            }
        }
        return WorkerSwap(kinds: allKinds.sorted(), added: allKinds.subtracting(oldKinds).sorted(), removed: removed.sorted(),
                          kept: kept.sorted())
    }

    /// 路由表变了(手改、设置页补齐、从停用里修好):主 Agent 能派的活跟着换
    func routesChanged(_ table: RouteTable) {
        tools.replaceKinds(dispatchable(in: table, kinds: Set(workers.map(\.profile.id)).subtracting(retiredKinds)))
    }

    /// 装新表前刚记下、投给去掉那种的派活,节点可能还没取:断开前让它取完(取到会回「没有这种 Agent」),
    /// 不然那张卡停在「已派」。最多等 2 秒,到点照样断开(剩下的下次启动按没跑完补失败)
    private func takeRemaining(_ kind: String, store: EventStore?) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline, (try? store?.hasPendingDelivery(for: kind)) == true {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 这种活还有没有没结束的任务:池子里排队或在跑的;看板上没结束的卡;投给它、还待取的事件
    /// (主 Agent 刚派出、已进日志,看板与池子都还没收到的那一小段)。日志库读不出时按「有」,从严留着
    private func hasWork(kind: String, store: EventStore?) -> Bool {
        if pool?.hasWork(kind: kind) == true { return true }
        if board.allCards.contains(where: { $0.kind == kind && !$0.column.isFinished }) { return true }
        guard let store else { return false }
        guard let pending = try? store.deliveries(for: kind, states: [.pending]) else { return true }
        return !pending.isEmpty
    }

    /// 主 Agent 能派的活:表里吃 task.<自己> 的干活 Agent(同 mainTools 的判定),带各自的一句话说明
    private func dispatchable(in table: RouteTable, kinds: Set<String>) -> [(id: String, summary: String)] {
        BuiltinRoutes.routeRules(for: .empty, workers: Array(kinds)).dispatchableKinds(in: table).map { kind in
            (id: kind, summary: workers.first { $0.profile.id == kind }?.profile.summary ?? kind)
        }
    }
}
