import Foundation

/// 一个 `services` 进程的账:接没接入、退过几次、什么时候再起(设计 c.2 的数)。纯数据,时刻由外面给
struct PluginSupervision: Sendable, Equatable {
    static let disconnectAfter: TimeInterval = 10
    static let failureWindow: TimeInterval = 600
    static let failureLimit = 5
    static let stableAfter: TimeInterval = 300
    static let longestDelay: TimeInterval = 60

    /// 在跑的那一次是第几次拉起;nil = 没在跑
    private(set) var instance: Int?
    private(set) var launchedAt: Date?
    private(set) var connected = false
    private(set) var lostAt: Date?
    private var holding = false
    private var releasedAt: Date?
    /// 从什么时候起没退、没断
    private var stableSince: Date?
    private(set) var failures: [Date] = []
    private(set) var failure: PluginFailure?

    /// 这时该拉起吗
    func isDue(_ now: Date) -> Bool {
        guard instance == nil else { return false }
        guard let failure else { return true }
        return failure.retryAt.map { $0 <= now } ?? false
    }

    /// 下一个要醒来看一眼的时刻
    var deadline: Date? {
        if instance == nil { return failure?.retryAt }
        return connected && !holding ? releasedAt?.addingTimeInterval(Self.disconnectAfter) : nil
    }

    mutating func launched(_ instance: Int, at now: Date) {
        self = PluginSupervision(failures: failures)
        self.instance = instance
        launchedAt = now
        stableSince = now
    }

    /// 进程退了或没拉起来:记一次,定下什么时候再起
    mutating func failed(_ reason: String, at now: Date) {
        var recent = failures.filter { now.timeIntervalSince($0) < Self.failureWindow }
        if let stableSince, now.timeIntervalSince(stableSince) >= Self.stableAfter { recent = [] }
        recent.append(now)
        let delay = min(pow(2, Double(recent.count)), Self.longestDelay)
        let retryAt = recent.count < Self.failureLimit ? now.addingTimeInterval(delay) : nil
        self = PluginSupervision(failures: recent)
        failure = PluginFailure(reason: reason, retryAt: retryAt, attempt: recent.count)
    }

    mutating func note(_ signal: PluginSignal, at now: Date) {
        guard instance != nil else { return }
        switch signal {
        case .holding:
            holding = true
            releasedAt = nil
            connect(at: now)
        case .released:
            holding = false
            releasedAt = now
        case .posted:
            connect(at: now)
        }
    }

    /// 离上一次 GET 结束够久了:算断开
    mutating func expire(at now: Date) {
        guard connected, !holding, let releasedAt, now.timeIntervalSince(releasedAt) >= Self.disconnectAfter else { return }
        connected = false
        lostAt = now
        stableSince = nil
        self.releasedAt = nil
    }

    private mutating func connect(at now: Date) {
        if !connected, lostAt != nil { stableSince = now }
        connected = true
        lostAt = nil
    }
}

extension PluginSupervision {
    init(failures: [Date] = []) {
        self.failures = failures
    }

    /// 几个进程合成插件的一个状态:有起不来的先说它(不再试的在前),都接入了才算接入
    static func state(of services: [(name: String, supervision: PluginSupervision)]) -> PluginState {
        let failed = services.compactMap { service in service.supervision.failure.map { (service.name, $0) } }
        if let (name, failure) = failed.first(where: { $0.1.retryAt == nil }) ?? failed.first {
            return .failed(PluginFailure(reason: "「\(name)」\(failure.reason)", retryAt: failure.retryAt, attempt: failure.attempt))
        }
        let waiting = services.map(\.supervision).filter { !$0.connected }
        guard let since = waiting.compactMap(\.launchedAt).min() else { return .connected(services: services.count) }
        return .launched(at: since, lostAt: waiting.compactMap(\.lostAt).max())
    }
}
