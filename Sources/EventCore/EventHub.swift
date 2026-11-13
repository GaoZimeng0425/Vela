import Foundation

/// 事件中心(ADR-0015):进程内枢纽——去重 → 盖章 → 记日志 → 按订阅分发。
/// 统一入口 SourceEvent,统一出口 SubscriberEvent;不解释事件语义。
/// 无人认领 = 只记录不唤醒(准入标准见 ADR-0015.4b)。
public actor EventHub {
    /// 事件链深度上限:超过只记录不派发,防 agent 处理事件时再发事件、自己唤醒自己无限循环
    public static let maxHops = 8

    private struct Subscriber {
        let token: UUID
        let agentID: String
        let matches: @Sendable (SubscriberEvent) -> Bool
        let continuation: AsyncStream<SubscriberEvent>.Continuation
    }

    private struct Key: Hashable {
        let source: String
        let id: String
    }

    private let log: EventLog
    private var subscribers: [Subscriber] = []
    /// 已收过的 (来源, id):启动时从日志恢复,重启后照样幂等
    private var seen: Set<Key>
    private var lastSeq: Int

    public init(log: EventLog) {
        self.log = log
        let lines = log.readAll()
        seen = Set(lines.map { Key(source: $0.event.source, id: $0.event.id) })
        lastSeq = lines.map(\.event.seq).max() ?? 0
    }

    /// 订阅:匹配的事件经 AsyncStream 送达;同 agentID 重复订阅替换旧流(旧流 finish)。
    public func subscribe(
        _ agentID: String,
        matching: @escaping @Sendable (SubscriberEvent) -> Bool
    ) -> AsyncStream<SubscriberEvent> {
        if let old = subscribers.firstIndex(where: { $0.agentID == agentID }) {
            subscribers.remove(at: old).continuation.finish()
        }
        var continuation: AsyncStream<SubscriberEvent>.Continuation?
        let stream = AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation = $0 }
        // onTermination:消费侧丢弃订阅时从注册表移除,不留死 continuation。
        // 按 token 移除而非 agentID:替换旧流时旧流的回调晚到,不能误删新订阅
        let token = UUID()
        continuation?.onTermination = { [weak self] _ in
            Task { await self?.remove(token: token) }
        }
        subscribers.append(Subscriber(token: token, agentID: agentID, matches: matching, continuation: continuation!))
        return stream
    }

    public func unsubscribe(_ agentID: String) {
        if let index = subscribers.firstIndex(where: { $0.agentID == agentID }) {
            subscribers.remove(at: index).continuation.finish()
        }
    }

    private func remove(token: UUID) {
        if let index = subscribers.firstIndex(where: { $0.token == token }) {
            subscribers.remove(at: index).continuation.finish()
        }
    }

    /// 统一入口。source 由调用方声明(attach 自动绑定源 id);
    /// causedBy = 处理哪条事件时发出的,用于计算事件链深度。
    /// 返回盖过章的事件;同 (来源, id) 已收过、或没能落盘则返回 nil(没落盘的不派发,来源可重发)。
    @discardableResult
    public func receive(
        _ event: SourceEvent,
        from source: String,
        causedBy parent: SubscriberEvent? = nil
    ) -> SubscriberEvent? {
        let key = Key(source: source, id: event.id)
        guard seen.insert(key).inserted else { return nil }  // 去重:来源重发直接丢弃

        // 深度只增不减:负数的 parent.hops 按 0 算,防伪造的父事件绕过上限
        let hops = parent.map { max(0, $0.hops) + 1 } ?? 0
        let stamped = SubscriberEvent(
            event, source: source, seq: lastSeq + 1,
            recordedAt: Date().timeIntervalSince1970, hops: hops
        )
        let matched = hops > Self.maxHops ? [] : subscribers.filter { $0.matches(stamped) }
        guard log.append(EventLogLine(event: stamped, routedTo: matched.map(\.agentID))) else {
            seen.remove(key)  // 没落盘:不占序号、不算收过、不派发
            return nil
        }
        lastSeq += 1
        for subscriber in matched {
            subscriber.continuation.yield(stamped)
        }
        return stamped
    }

    /// 注册并启动一个事件源:它交出的事件一律盖上它的 id 作为来源。
    public func attach(_ source: EventSource) async {
        let sourceID = source.id
        await source.start(emitting: { [weak self] event in
            await self?.receive(event, from: sourceID)
        })
    }
}
