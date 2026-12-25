import EventCore
import Foundation
import Session
import TaskBoard

/// 启动时给上次「有动作、没结果」的各补一条失败(设计 d.7)。要在插件节点接上之前做:这时投递还「待取」的,
/// 一定没交到它手上,可以说没做;别的分不清服务领没领走,一律按可能做了说。
enum PluginActionRecovery {
    /// 只读动作与结果这两类(按类型走索引):事件库可能有几百兆,整库读进来太占内存。没有动作就连结果也不读
    static func read(_ store: EventStore) throws -> [SubscriberEvent] {
        let actions = try store.events(ofType: "action.*").events
        guard !actions.isEmpty else { return [] }
        return try actions + store.events(ofType: "outcome.*").events
    }

    static func run(hub: EventHub) async {
        guard let store = await hub.store else { return }
        let events: [SubscriberEvent]
        let pending: Set<Int>
        do {
            events = try read(store)
            guard !events.isEmpty else { return }
            pending = Set(try store.deliveries(for: PluginRoutes.nodeID, states: [.pending]).map(\.seq))
        } catch {
            DebugLog.write("插件:启动时查没有结果的动作失败,这次不补:\(error)")
            return
        }
        let settled = Set(events.filter { $0.type.hasPrefix("outcome.") }.compactMap(\.subject))
        for action in events where action.type.hasPrefix("action.") && action.seq <= store.startupBoundary {
            guard let number = action.subject, !settled.contains(number) else { continue }
            let failure: PluginActionFailure = pending.contains(action.seq)
                ? .notDone("Vela 重启了,这件还没交给插件,没有做。")
                : .unknown("Vela 重启了,不确定这件做没做。先问用户要不要重来。")
            await hub.receive(addressed(PluginOutcome.failed(action, number: number, failure: failure)),
                              from: PluginRoutes.nodeID, after: action)
        }
    }

    /// 干活 Agent 的任务已经按「进程重启」算失败了:往上交给主 Agent
    private static func addressed(_ event: SourceEvent) -> SourceEvent {
        guard case .object(var body) = event.body else { return event }
        body["to"] = .string(TaskEventType.mainKind)
        return SourceEvent(id: event.id, type: event.type, subject: event.subject, summary: event.summary, body: .object(body))
    }
}
