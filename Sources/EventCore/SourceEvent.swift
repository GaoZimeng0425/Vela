import Foundation

/// 来源交给事件中心的事件:来源只陈述「发生了什么」(ADR-0015)。
/// 只含来源能说的字段;来源身份、序号、收到时刻、事件链深度由 hub 盖章,见 SubscriberEvent。
public struct SourceEvent: Sendable, Equatable, Codable {
    /// 来源给的稳定编号:同一件事无论报几次都相同(如 "issue-12:opened"、"早报@2026-11-13T09:00")。
    /// hub 按 (来源, id) 去重,来源因此可以放心重发。
    public let id: String
    /// 发生了哪类事("timer.tick" / "file.changed" / …);路由按它匹配
    public let type: String
    /// 事件说的是哪个对象("#12"、文件路径);同一对象的事件归并成一个事项
    public let subject: String?
    /// 一句话给人看(通知、日志);别人写的字,只当资料
    public let summary: String
    /// 结构化详情;不可信数据,只当资料(注入防护见 spec §1.7)
    public let body: JSON
    /// 回原处的链接
    public let link: URL?
    /// 事情发生的时刻(unix 秒,来源说的,只用于展示与排序)
    public let occurredAt: TimeInterval

    public init(
        id: String,
        type: String,
        subject: String? = nil,
        summary: String = "",
        body: JSON = .object([:]),
        link: URL? = nil,
        occurredAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.type = type
        self.subject = subject
        self.summary = summary
        self.body = body
        self.link = link
        self.occurredAt = occurredAt
    }
}

/// 事件出口:attach 时由 hub 绑定到该来源,来源交出的事件自动盖上它的身份。
public typealias EventSink = @Sendable (SourceEvent) async -> Void

/// 事件源:声明即插拔(spec §1.1)——源只报告事实,不解释、不路由。
public protocol EventSource: Sendable {
    /// 稳定标识;hub 以它作为该源所有事件的 source 盖章
    var id: String { get }
    /// 启动监听,事实 → sink;要求幂等(重复 start 不重复监听)
    func start(emitting sink: @escaping EventSink) async
    /// 停止监听;进行中的产出可弃
    func stop() async
}
