import Foundation
import AgentCore

/// 统一事件:入向事实的最小载体(ADR-0015)。
/// 事件只陈述「发生了什么」;唤醒谁由订阅路由决定,无人认领=只记录不唤醒。
/// 准入标准是源设计约束(能直接唤醒 agent 的入向事实才进总线),Hub 不做运行时检查。
public struct VelaEvent: Sendable, Equatable, Codable {
    /// 幂等去重键
    public let id: UUID
    /// 源标识("timer" / "fswatch" / "notification" / …)
    public let source: String
    /// 源内类型("tick" / "change" / "didPost" / …)
    public let type: String
    /// 载荷,对源开放;内容视为不可信数据(注入防护见 spec §1.7)
    public let fact: JSONValue
    /// 发生时刻(unix 秒)
    public let occurredAt: TimeInterval
    /// 会话归属(可选;路由层用)
    public let conversationID: String?

    public init(
        id: UUID = UUID(),
        source: String,
        type: String,
        fact: JSONValue = .object([:]),
        occurredAt: TimeInterval = Date().timeIntervalSince1970,
        conversationID: String? = nil
    ) {
        self.id = id
        self.source = source
        self.type = type
        self.fact = fact
        self.occurredAt = occurredAt
        self.conversationID = conversationID
    }
}

/// 事件出口:源产出的事实经此投入 Hub。
public typealias EventSink = @Sendable (VelaEvent) async -> Void

/// 事件源:声明即插拔(spec §1.1)——源只报告事实,不解释、不路由。
public protocol EventSource: Sendable {
    /// 稳定标识,订阅匹配用
    var id: String { get }
    /// 启动监听,事实 → sink;要求幂等(重复 start 不重复监听)
    func start(emitting sink: @escaping EventSink) async
    /// 停止监听;进行中的产出可弃
    func stop() async
}
