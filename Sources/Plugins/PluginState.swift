import Foundation

/// 插件现在的样子(设计第 5 节:五个状态)
public enum PluginState: Sendable, Equatable {
    case off
    /// 进程拉起了、还没接入(at = 最早那个没接入的什么时候拉起的);lostAt = 接入过、又断开的时刻
    case launched(at: Date, lostAt: Date?)
    /// 常驻的都接入了,几个
    case connected(services: Int)
    /// 缺哪几个参数
    case needsConfig(missing: [String])
    case failed(PluginFailure)
}

public struct PluginFailure: Sendable, Equatable {
    public let reason: String
    /// 下次自动重试的时刻;nil = 不再试
    public let retryAt: Date?
    /// 10 分钟里第几次
    public let attempt: Int

    public init(reason: String, retryAt: Date?, attempt: Int) {
        self.reason = reason
        self.retryAt = retryAt
        self.attempt = attempt
    }
}

/// 这次要起什么。每次启动现取:改了参数,重启就用上新的
public enum PluginLaunch: Sendable, Equatable {
    case services([PluginProcessSpec])
    case needsConfig([String])
}

/// 起不了、重试也没用(文件夹不见了、清单读不出)
public struct PluginLaunchError: Error, Equatable {
    public let reason: String

    public init(_ reason: String) {
        self.reason = reason
    }
}

/// 一个在跑的 `services` 进程
public protocol PluginRunning: Sendable {
    /// 停掉它和它起的子孙进程,停稳才返回;已经退了的只收子孙
    func stop() async
}

/// PluginService 对外只认这一个口,测试给假的
public protocol PluginConnecting: Sendable {
    /// 拉起一个进程;拉不起抛错。`onExit`:进程退了(带一句怎么退的)
    func spawn(_ spec: PluginProcessSpec, onExit: @escaping @Sendable (String) -> Void) async throws -> any PluginRunning
}

/// /events 入口看到的某个进程的动静
public enum PluginSignal: Sendable, Equatable {
    /// 领动作的 GET 挂上了
    case holding
    /// 那条 GET 结束了
    case released
    /// 交来了一条合规的 POST
    case posted
}

public protocol PluginClock: Sendable {
    func now() -> Date
    /// 睡到那个时刻;任务被取消就提前返回
    func sleep(until deadline: Date) async
}

public struct SystemPluginClock: PluginClock {
    public init() {}

    public func now() -> Date { Date() }

    public func sleep(until deadline: Date) async {
        let seconds = deadline.timeIntervalSinceNow
        guard seconds > 0 else { return }
        try? await Task.sleep(for: .seconds(seconds))
    }
}
