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

/// 动作的结果事件。编号固定为 `outcome:<动作号>`:一件动作只会有一份结果,补发、重发都撞不出第二份
enum PluginOutcome {
    /// `action` 是那条 `action.<插件>.<动作>` 事件;收件人取自它的 `by`(程序写的,服务碰不到)
    static func failed(_ action: SubscriberEvent, number: String, failure: PluginActionFailure) -> SourceEvent {
        let (sure, message) = switch failure {
        case .notDone(let message): (true, message)
        case .unknown(let message): (false, message)
        }
        var body: [String: JSON] = ["sure": .bool(sure), "content": .string(message)]
        if case .object(let asked) = action.body { body["to"] = asked["by"] }
        return SourceEvent(id: "outcome:\(number)", type: "outcome.failed." + action.type.dropFirst("action.".count),
                           subject: number, summary: action.summary, body: .object(body))
    }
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
