import Foundation
import AgentCore

/// 重试策略(ADR-0026 4.1):值不值得重试只认 `modelFailure(of:).isRetryable`(网络、5xx、429、超时、
/// 吐字后断流、空响应;取消、其余 4xx、账户额度或套餐的问题不重试);最多 10 次;第 n 次重试前等 0.5 秒 × 2^(n-1),封顶 10 秒,
/// 带 ±10% 抖动;n 取事件带来的尝试序号(每个请求各自计数,循环已按步计);服务端给了「多久后再试」就用它,
/// 超过封顶就不重试了(按重试用尽收尾)。等待与重发都由循环做,这里只算结论——纯决策,好单测
public struct RetryPolicy: Sendable {
    /// 最多重试几次
    public let maxRetries: Int
    /// 第一次重试前等多久
    public let baseDelay: Duration
    /// 单次等待的封顶:超过它(含服务端要求的)就不重试了
    public let maxDelay: Duration
    /// 抖动幅度(±比例)
    public let jitterFraction: Double

    public init(maxRetries: Int = 10, baseDelay: Duration = .seconds(0.5), maxDelay: Duration = .seconds(10),
                jitterFraction: Double = 0.1) {
        self.maxRetries = maxRetries
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.jitterFraction = jitterFraction
    }

    /// 一次重试的结论
    public struct Plan: Sendable, Equatable {
        /// 等多久再重发;nil = 不重试(不值得、重试用尽、服务端要求等得超过封顶)
        public let wait: Duration?
        /// 原因(记进会话记录的重试行)
        public let reason: String
    }

    /// 第 `attempt` 次尝试失败后的结论。`random` 交回 0...1 的抖动源(测试注入;生产用系统随机)
    public func plan(attempt: Int, error: any Error, random: () -> Double = { Double.random(in: 0...1) }) -> Plan {
        let failure = modelFailure(of: error)
        guard failure.isRetryable else {
            return Plan(wait: nil, reason: "\(Self.label(of: failure)),不值得重试")
        }
        guard attempt <= maxRetries else {
            return Plan(wait: nil, reason: "已重试 \(maxRetries) 次,按重试用尽收尾")
        }
        if let retryAfter = failure.retryAfter {
            let asked = Self.seconds(retryAfter)
            let cap = Self.seconds(maxDelay)
            if asked > cap {
                return Plan(wait: nil, reason: "服务端要求等 \(asked) 秒,超过 \(cap) 秒的封顶,不再重试")
            }
            let label = Self.label(of: failure)
            return Plan(wait: retryAfter, reason: "\(label),按服务端要求等 \(asked) 秒")
        }
        let baseSeconds = min(Self.preciseSeconds(baseDelay) * pow(2, Double(attempt - 1)), Self.preciseSeconds(maxDelay))
        let jitter = 1 + (random() * 2 - 1) * jitterFraction
        return Plan(wait: .seconds(baseSeconds * jitter), reason: Self.label(of: failure))
    }

    /// 错误分类的人话(重试行的「原因」)
    static func label(of failure: ModelFailure) -> String {
        switch failure.kind {
        case .network: "网络错误"
        case .server: "服务端出错(5xx)"
        case .rateLimited: "被限流(429)"
        case .timedOut: "请求超时"
        case .streamBroke: "回复流中断"
        case .emptyReply: "空回复"
        case .rejected: "请求被拒(其余 4xx 等)"
        case .quota: "账户额度或套餐不可用(欠费、到期、没权限或用量到顶)"
        case .overflow: "上下文超长"
        case .cancelled: "已取消"
        }
    }

    /// 秒数(文案里说「服务端要求等 N 秒」用;四舍五入)
    static func seconds(_ duration: Duration) -> Int {
        Int(Self.preciseSeconds(duration).rounded())
    }

    /// 秒数(算退避用,不取整)
    static func preciseSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// 时长 → 毫秒(重试行落盘用;四舍五入)
    public static func milliseconds(_ duration: Duration) -> Int {
        let value = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return Int(value.rounded())
    }
}

/// 重试挂钩(ADR-0026 4.1),挂在「请求出错后」:问 RetryPolicy → 交结论 → 记一行会话记录 → 报浮窗。
/// 不留状态:第几次由事件带着(attempt);说明放弃(不值得重试、重试用尽)时循环按模型出错收尾。
/// `journal` 记重试行(主 Agent 经记录端中转取当前记录端,干活 Agent 用这次运行的记录端);
/// `report` 报浮窗「模型连不上,第 N 次重试」;`clear` 在重试结束(成功或放弃)与运行结束时交回浮窗——
/// 主 Agent 不用(下一拍「思考中」会换掉它,放弃时收尾走「出错」),干活 Agent 的浮窗经它交回
struct ModelRetryHook {
    /// 浮窗上的话(用户拍板的文案)
    static func panelText(attempt: Int) -> String { "模型连不上,第 \(attempt) 次重试" }

    /// 「报过浮窗还没交回」的标记:重试成功的那条回复入账时(或放弃时)交回。锁保护,挂钩经得起并发
    private final class Showing: @unchecked Sendable {
        private let lock = NSLock()
        private var showing = false
        func mark() { lock.withLock { showing = true } }
        /// 取走:报过才交回,交回一次就清
        func take() -> Bool { lock.withLock { let was = showing; showing = false; return was } }
    }

    @discardableResult
    init(policy: RetryPolicy,
         journal: @escaping @Sendable (JournalEntry.Retry) async -> Void,
         report: @escaping @Sendable (Int) async -> Void = { _ in },
         clear: @escaping @Sendable () async -> Void = {},
         on events: LoopEvents) {
        let showing = Showing()
        events.on("重试策略") { [policy, journal, report, clear] (event: RequestDidFail) -> RetryDecision in
            let plan = policy.plan(attempt: event.attempt, error: event.error)
            guard let wait = plan.wait else {
                if showing.take() { await clear() }  // 放弃了:浮窗交回,别挂着「第 N 次重试」
                return .giveUp
            }
            await journal(JournalEntry.Retry(attempt: event.attempt, waitMs: RetryPolicy.milliseconds(wait),
                                             reason: plan.reason))
            showing.mark()
            await report(event.attempt)
            return .retry(after: wait)
        }
        events.on("重试策略") { [clear] (event: Appended) in
            // 重试后的请求成了(回复入账):浮窗交回。只认回复条目;被截断的半句(也是回复)同样算结束
            guard let item = event.entry.item, case .assistant = item, showing.take() else { return }
            await clear()
        }
        events.on("重试策略") { [clear] (_: RunDidEnd) in
            // 运行收尾也交回:在退避等待中被停止时既没有回复入账、也没有「放弃」的结论,只靠上面两条浮窗会一直挂着。
            // 「取走」只成立一次,回复入账那条已经交回过的这里不会再交
            if showing.take() { await clear() }
        }
    }
}
