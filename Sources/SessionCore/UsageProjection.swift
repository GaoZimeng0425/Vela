import Foundation

// 用量投影:Vela 自有,DSH 没有对应物。切换后每步的用量随回复入账在 `assistant/message.usage` 上
// (ADR-0026 第 3 节的读法),标题栏的上下文行读最近一条,任务卡的用量行读会话累计
// (ADR-0033 第 11.6 节)。
//
// 键名 "usage",stateVersion 1。带视图,进投影缓存与摘要键集合。

/// 可选计数的累计:只在这一项每条都报了时才给和;有一条没报,和就无从谈起。
struct OptionalSum: Sendable, Equatable, Codable {
    var sum = 0
    var count = 0
    var missing = false

    mutating func add(_ value: Int?) {
        count += 1
        if let value {
            sum += value
        } else {
            missing = true
        }
    }

    /// 每条都报了才是和;一条都没收过,或有一条没报,都是 nil。
    var total: Int? { (count == 0 || missing) ? nil : sum }
}

public struct UsageState: Sendable, Equatable, Codable {
    /// 最近一条报了用量的回复的用量;一条都没有时为 nil。
    public var latest: TokenUsage?
    var inputTokens = 0
    var outputTokens = 0
    var totalTokens = OptionalSum()
    var cacheReadTokens = OptionalSum()
    var cacheWriteTokens = OptionalSum()
    var reasoningTokens = OptionalSum()

    public init() {}
}

/// `usage` 投影的视图:最近一条与会话累计。
public struct UsageView: Sendable, Equatable, Codable {
    public var latest: TokenUsage?
    /// 这场会话全部回复的用量合计;可选项只在每条回复都报了的时候才有。
    public var total: TokenUsage

    public init(latest: TokenUsage?, total: TokenUsage) {
        self.latest = latest
        self.total = total
    }
}

/// `usage` 投影:从每条 `assistant/message.usage` 折最近一条与累计。
public struct UsageProjection: SessionProjectionWiring {
    public static let key = "usage"
    public static let stateVersion = 1
    public typealias State = UsageState
    public typealias View = UsageView

    public init() {}

    public static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> UsageState {
        UsageState()
    }

    /// 折算:带用量的回复更新最近一条并累加;没报用量的回复与别的事件原样返回传入的状态。
    /// 压缩不重置累计:被盖掉的回复照样算在这场会话头上。
    public func apply(_ state: UsageState, event: SessionEvent) throws -> UsageState {
        guard case .assistantMessage(let data) = event.data, let usage = data.usage else { return state }
        var next = state
        next.latest = usage
        next.inputTokens += usage.inputTokens
        next.outputTokens += usage.outputTokens
        next.totalTokens.add(usage.totalTokens)
        next.cacheReadTokens.add(usage.cacheReadTokens)
        next.cacheWriteTokens.add(usage.cacheWriteTokens)
        next.reasoningTokens.add(usage.reasoningTokens)
        return next
    }

    public func view(_ state: UsageState) -> UsageView {
        UsageView(latest: state.latest, total: TokenUsage(
            inputTokens: state.inputTokens,
            outputTokens: state.outputTokens,
            totalTokens: state.totalTokens.total,
            cacheReadTokens: state.cacheReadTokens.total,
            cacheWriteTokens: state.cacheWriteTokens.total,
            reasoningTokens: state.reasoningTokens.total))
    }
}
