import Foundation

/// 事件总线(ADR-0015):进程内枢纽——去重 → 记日志 → 按订阅分发。
/// 不解释事件语义;无人认领 = 只记录不唤醒(准入标准见 ADR-0015.4b)。
public actor EventHub {
    private struct Subscriber {
        let agentID: String
        let matches: @Sendable (VelaEvent) -> Bool
        let continuation: AsyncStream<VelaEvent>.Continuation
    }

    private let log: EventLog
    private var subscribers: [Subscriber] = []
    /// 近期已见事件 id(环形窗口,防源重推;不做全历史去重——事件日志才是全史)
    private var recentIDs: [UUID] = []
    private let recentCapacity = 256

    public init(log: EventLog) {
        self.log = log
    }

    /// 订阅:匹配的事件经 AsyncStream 送达;同 agentID 重复订阅替换旧流(旧流 finish)。
    public func subscribe(
        _ agentID: String,
        matching: @escaping @Sendable (VelaEvent) -> Bool
    ) -> AsyncStream<VelaEvent> {
        if let old = subscribers.firstIndex(where: { $0.agentID == agentID }) {
            subscribers.remove(at: old).continuation.finish()
        }
        var continuation: AsyncStream<VelaEvent>.Continuation?
        let stream = AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation = $0 }
        // onTermination:消费侧丢弃订阅时从注册表移除,不留死 continuation
        continuation?.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(agentID) }
        }
        subscribers.append(Subscriber(agentID: agentID, matches: matching, continuation: continuation!))
        return stream
    }

    public func unsubscribe(_ agentID: String) {
        if let index = subscribers.firstIndex(where: { $0.agentID == agentID }) {
            subscribers.remove(at: index).continuation.finish()
        }
    }

    /// 源/调试入口:事件的统一进站口。
    public func receive(_ event: VelaEvent) {
        guard !recentIDs.contains(event.id) else { return }  // 去重:源重推直接丢弃
        recentIDs.append(event.id)
        if recentIDs.count > recentCapacity { recentIDs.removeFirst(recentIDs.count - recentCapacity) }

        let matched = subscribers.filter { $0.matches(event) }
        log.append(EventLogLine(event: event, routedTo: matched.map(\.agentID)))
        for subscriber in matched {
            subscriber.continuation.yield(event)
        }
    }

    /// 注册并启动一个事件源(源产出 → receive)。
    public func attach(_ source: EventSource) async {
        await source.start(emitting: { [weak self] event in
            await self?.receive(event)
        })
    }
}
