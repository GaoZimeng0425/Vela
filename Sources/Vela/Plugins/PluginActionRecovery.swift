import EventCore
import Foundation
import Session
import TaskBoard

/// 启动时给上次「有动作、没结果」的各补一条失败(设计 d.7)。要在插件节点接上之前做:这时投递还「待取」的,
/// 一定没交到它手上,可以说没做;别的分不清服务领没领走,一律按可能做了说。
enum PluginActionRecovery {
    /// 只读动作与结果这两类(按类型走索引):事件库可能有几百兆,整库读进来太占内存。
    /// 结果只取编号,不读正文(插件回的话可以很长);没有动作就连编号也不取
    static func read(_ store: EventStore) throws -> (actions: [SubscriberEvent], settled: Set<String>) {
        let actions = try store.events(ofType: "action.*").events
        guard !actions.isEmpty else { return ([], []) }
        return try (actions, store.subjects(ofType: "outcome.*"))
    }

    static func run(hub: EventHub) async {
        guard let store = await hub.store else { return }
        let actions: [SubscriberEvent]
        let settled: Set<String>
        let pending: Set<Int>
        do {
            (actions, settled) = try read(store)
            guard !actions.isEmpty else { return }
            pending = Set(try store.deliveries(for: PluginRoutes.nodeID, states: [.pending]).map(\.seq))
        } catch {
            DebugLog.write("插件:启动时查没有结果的动作失败,这次不补:\(error)")
            return
        }
        for action in actions where action.seq <= store.startupBoundary {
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
