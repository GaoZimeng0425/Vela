import Foundation

/// 这件任务正在操作的应用(ADR-0021 第 4 条 2026-12-14 改正):open_app 成功即改成打开的应用;
/// 目标为空时,那次屏幕观察把看到的前台应用记成它。之后观察、find_control、前台守卫、状态块的动作目标
/// 都经 ScreenContext 的 `ActionTarget` 以它为准——不管 Vela 在不在前台、用户切去了哪个应用;
/// 确认门控与前台守卫按每次调用算一次的落点应用判(带 ref 按元素属主,否则就是它)。
///
/// 按运行隔离:看屏幕的干活 Agent 把整次运行包进 `TaskTarget.$current.withValue(TaskTarget())`,
/// 观察与工具都在这次运行的任务树里(非结构化 Task 继承 TaskLocal;detached 不继承),
/// 读到的是同一份;不看屏幕的(如 rewrite)不包,current 为 nil。
public final class TaskTarget: @unchecked Sendable {
    public struct App: Sendable, Equatable {
        public let pid: pid_t
        public let name: String?

        public init(pid: pid_t, name: String?) {
            self.pid = pid
            self.name = name
        }
    }

    /// 当前运行的目标记录(nil = 不在看屏幕的干活 Agent 运行里)
    @TaskLocal public static var current: TaskTarget?

    private let lock = NSLock()
    private var latest: App?

    public init() {}

    /// 最近一次记下的应用(还没观察过、没 open_app 过 = nil)
    public var app: App? { lock.withLock { latest } }

    public func note(pid: pid_t, name: String?) {
        lock.withLock { latest = App(pid: pid, name: name) }
    }

    /// 清掉目标(open_app 打开了却认不出是哪个进程):下一次观察重新记
    public func clear() {
        lock.withLock { latest = nil }
    }
}
