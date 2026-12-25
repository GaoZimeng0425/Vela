import Foundation

/// 报事的限速(令牌桶):一个插件一个,按插件算、不按进程;只管报事,不管领与回
struct PluginRateLimit: Sendable, Equatable {
    static let perMinute = 60.0
    static let burst = 20.0

    private let available: Double
    private let updated: Date

    init(now: Date) {
        self.init(available: Self.burst, updated: now)
    }

    private init(available: Double, updated: Date) {
        self.available = available
        self.updated = updated
    }

    /// 取一个名额:取到了 `retryAfter` 是 nil,没取到是还要等几秒
    func taking(now: Date) -> (limit: PluginRateLimit, retryAfter: Int?) {
        let perSecond = Self.perMinute / 60
        let refilled = min(Self.burst, available + max(0, now.timeIntervalSince(updated)) * perSecond)
        guard refilled >= 1 else {
            return (PluginRateLimit(available: refilled, updated: now), Int(((1 - refilled) / perSecond).rounded(.up)))
        }
        return (PluginRateLimit(available: refilled - 1, updated: now), nil)
    }
}
