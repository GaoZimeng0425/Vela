import Foundation

/// 节点收到的事件(经投递):来源交来的内容原样保留,加上 hub 盖的章(ADR-0015 / ADR-0023)。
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
    /// hub 的单调序号(日志库里的主键),节点的处理位置(cursor)就是它
    public let seq: Int
    /// hub 收到的时刻(可信,用于超时与排查)
    public let recordedAt: TimeInterval
    /// 事件链深度:入口事件为 0,经产出句柄派生的(与组装根接在某条后面补发的)= 前一条 + 1;只记录,不设上限(ADR-0023 第 5 条)
    public let hops: Int
    /// 根事件序号:入口事件 = 自己的 seq,派生与补发的继承前一条的 rootSeq;
    /// 按它一筛就是一次完整流转(ADR-0023 第 6 条)
    public let rootSeq: Int

    init(_ event: SourceEvent, source: String, seq: Int, recordedAt: TimeInterval, hops: Int, rootSeq: Int) {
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
        self.rootSeq = rootSeq
    }
}
