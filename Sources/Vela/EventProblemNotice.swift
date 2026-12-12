import Foundation
import EventCore
import Session

/// 事件地基的问题怎么告诉用户:一律记日志;只有路由表加载的错误与日志库读写错误弹浮窗,
/// 警告只记日志。同类问题(严重度 + 首句)30 秒内只弹一次,下次弹时带上这期间压下的条数。
final class EventProblemNotice: @unchecked Sendable {
    static let window: TimeInterval = 30

    private let lock = NSLock()
    private var lastShown: [String: Date] = [:]
    private var suppressed: [String: Int] = [:]
    private let now: @Sendable () -> Date
    private let show: @Sendable (String) -> Void

    init(now: @escaping @Sendable () -> Date = Date.init, show: @escaping @Sendable (String) -> Void) {
        self.now = now
        self.show = show
    }

    func report(_ problem: EventCoreProblem) {
        AgentFlow.dbg("EventCore \(problem.area.rawValue) \(problem)")
        guard problem.severity == .error, problem.area == .routeTable || problem.area == .storage else { return }
        let key = "\(problem.severity.rawValue)|\(Self.firstSentence(problem.message))"
        let text: String? = lock.withLock {
            let time = now()
            if let last = lastShown[key], time.timeIntervalSince(last) < Self.window {
                suppressed[key, default: 0] += 1
                return nil
            }
            lastShown[key] = time
            let count = suppressed.removeValue(forKey: key) ?? 0
            return count > 0 ? "\(problem.message)(之前 30 秒内另有 \(count) 条同类)" : problem.message
        }
        if let text { show(text) }
    }

    /// 首句:到第一个「,」「:」「(」「。」为止(后面通常是 id、序号这类每条都不同的细节)
    static func firstSentence(_ message: String) -> Substring {
        message.prefix { !",:(。".contains($0) }
    }
}
