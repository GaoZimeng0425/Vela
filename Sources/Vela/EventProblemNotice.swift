import EventCore
import Foundation
import Session

/// 事件地基的问题怎么告诉用户:一律记日志;只有路由表加载的错误与日志库读写错误弹浮窗,
/// 警告只记日志。同类问题(严重度 + 首句,数字串归一)30 秒内只弹一次,下次弹时带上这期间压下的条数。
/// 一次路由表加载产生多条错误时合并成一条摘要弹出,全文照记日志。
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
        DebugLog.write("EventCore \(problem.area.rawValue) \(problem)")
        guard Self.shouldShow(problem) else { return }
        notify(problem)
    }

    /// 不论哪一块的问题都弹(照样记日志、照样节流):给组装根自己汇总过的提示用,如启动时看板重放的跳过汇总
    func announce(_ problem: EventCoreProblem) {
        DebugLog.write("EventCore \(problem.area.rawValue) \(problem)")
        notify(problem)
    }

    /// 一次路由表加载 / 重载的全部问题:逐条记日志,要弹的错误合并成一条摘要。
    /// 表没采用时摘要写明:沿用改坏之前那份,或没有可沿用的、Agent 功能停用
    func reportLoad(_ load: RouteTableLoad, tableName: String = "routes.json") {
        load.problems.forEach { DebugLog.write("EventCore \($0.area.rawValue) \($0)") }
        let shown = load.problems.filter(Self.shouldShow)
        if load.origin == .previous || load.origin == .invalid {
            let count = max(shown.count, 1)
            let first = shown.first?.message ?? "见日志"
            let summary = EventCoreProblem.error(load.origin == .previous
                ? "\(tableName) 没采用(\(count) 处错误,首条:\(first)),沿用改坏之前的表"
                : "\(tableName) 有 \(count) 处错误,Agent 功能已停用(首条:\(first))", area: .routeTable)
            DebugLog.write("EventCore \(summary.area.rawValue) \(summary)")
            notify(summary)
            return
        }
        guard let first = shown.first else { return }
        notify(shown.count == 1 ? first
            : .error("路由表有 \(shown.count) 处错误:\(first.message)(其余见日志)", area: first.area))
    }

    private static func shouldShow(_ problem: EventCoreProblem) -> Bool {
        problem.severity == .error && (problem.area == .routeTable || problem.area == .storage)
    }

    private func notify(_ problem: EventCoreProblem) {
        let key = "\(problem.severity.rawValue)|\(Self.throttleKey(problem.message))"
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

    /// 节流键:首句(到第一个「,」「:」「(」「。」为止,后面通常是 id、序号这类细节),
    /// 其中的数字串归一成 #,带不同序号的同一类问题算同一类
    static func throttleKey(_ message: String) -> String {
        String(message.prefix { !",:(。".contains($0) })
            .replacing(/[0-9]+/, with: "#")
    }
}
