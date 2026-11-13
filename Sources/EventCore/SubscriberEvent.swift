import Foundation

/// 订阅者收到的事件:来源交来的内容原样保留,加上 hub 盖的章(ADR-0015)。
/// 盖章字段只有 hub 能写——来源交的 SourceEvent 里没有它们,结构上填不了。
public struct SubscriberEvent: Sendable, Equatable, Codable {
    // 来源说的
    public let id: String
    public let type: String
    public let subject: String?
    public let summary: String
    public let body: JSON
    public let link: URL?
    public let occurredAt: TimeInterval

    // hub 盖的章
    /// 哪个来源交的:attach 时绑定,事件自己报不了
    public let source: String
    /// hub 的单调序号,订阅者可据此「从第 N 条接着读」
    public let seq: Int
    /// hub 收到的时刻(可信,用于超时与排查)
    public let recordedAt: TimeInterval
    /// 事件链深度:外部事实为 0,处理事件时再发的事件 = 触发者 + 1;超过上限只记录不派发
    public let hops: Int

    init(_ event: SourceEvent, source: String, seq: Int, recordedAt: TimeInterval, hops: Int) {
        id = event.id
        type = event.type
        subject = event.subject
        summary = event.summary
        body = event.body
        link = event.link
        occurredAt = event.occurredAt
        self.source = source
        self.seq = seq
        self.recordedAt = recordedAt
        self.hops = hops
    }
}
