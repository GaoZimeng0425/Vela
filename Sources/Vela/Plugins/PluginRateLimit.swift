import Foundation

/// POST 的限速(令牌桶),按插件算:换令牌、重启、多写几个 `services` 都不多一份额度。领动作的 GET 不算。
/// 两层:解析正文之前每个 POST 都扣(不合规的解起来一样费事);解析出是报事的再扣一次,结果不受报事拖累
struct PluginRateLimit: Sendable, Equatable {
    struct Quota: Sendable, Equatable {
        let perMinute: Double
        let burst: Double

        static let posts = Quota(perMinute: 120, burst: 40)
        static let reports = Quota(perMinute: 60, burst: 20)
    }

    private let quota: Quota
    private let available: Double
    private let updated: Date

    init(_ quota: Quota, now: Date) {
        self.init(quota, available: quota.burst, updated: now)
    }

    private init(_ quota: Quota, available: Double, updated: Date) {
        self.quota = quota
        self.available = available
        self.updated = updated
    }

    /// 取一个名额:取到了 `retryAfter` 是 nil,没取到是还要等几秒
    func taking(now: Date) -> (limit: PluginRateLimit, retryAfter: Int?) {
        let perSecond = quota.perMinute / 60
        let refilled = min(quota.burst, available + max(0, now.timeIntervalSince(updated)) * perSecond)
        guard refilled >= 1 else {
            return (PluginRateLimit(quota, available: refilled, updated: now), Int(((1 - refilled) / perSecond).rounded(.up)))
        }
        return (PluginRateLimit(quota, available: refilled - 1, updated: now), nil)
    }
}
