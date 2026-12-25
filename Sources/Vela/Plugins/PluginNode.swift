import EventCore

/// 一件动作没做成的两种说法
enum PluginActionFailure: Sendable, Equatable {
    /// 没有做:可以放心重来
    case notDone(String)
    /// 不确定做没做:先问用户
    case unknown(String)
}

/// 收下时套不上的投递:抛给 hub,这条记「出错」带原因
struct PluginDeliveryRejected: Error, CustomStringConvertible {
    let description: String
}

/// EventHub 上的插件节点:收 `action.*`,放进动作表;收不下的当场回一条失败。
/// 它不等服务做完——不然同一时刻只能有一件动作在路上。
struct PluginNode: EventNode {
    var id: String { PluginRoutes.nodeID }
    /// 启动界线:不大于它的是上次进程留下的,不交给插件(它做的事撤不回;失败由启动时补)
    let startupBoundary: Int
    /// 交给动作表:nil = 收下了,等服务来领
    let offer: @Sendable (String, EmitHandle) async -> PluginActionFailure?

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        guard event.type.hasPrefix("action."), let number = event.subject else {
            throw PluginDeliveryRejected(description: "插件节点不收「\(event.type)」")
        }
        guard event.seq > startupBoundary else { throw PluginDeliveryRejected(description: "进程重启时丢弃") }
        guard let failure = await offer(number, emit) else { return }
        if await emit.submit(PluginOutcome.failed(event, number: number, failure: failure)) == .refused {
            throw PluginDeliveryRejected(description: "动作 \(number) 的失败没能记下")
        }
    }
}
