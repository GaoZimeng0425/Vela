import AppKit
import Foundation
import AgentCore

/// 动作目标(ADR-0021 第 4 条 2026-12-14 改正):这件任务要操作的应用,全进程唯一的解析处。
/// 观察(`AXSnapshotter.capture`)、find_control、确认门控、前台守卫、状态块里的前台五处都调它,不各算各的。
///
/// 顺序:元素属主(带 ref 的动作)→ 这件任务的目标(`TaskTarget`)→ Vela 以外最近在前台的应用。
/// 任务一旦有目标,不管 Vela 在不在前台、用户自己切去了哪个应用,都以它为准;
/// 只有 open_app,或目标为空时的那次观察,才改目标。
public struct ActionTarget: Sendable {
    public enum Resolution: Sendable, Equatable {
        case app(FrontmostApp)
        /// 元素属主或这件任务的目标已退出(名字取记下时的)
        case exited(name: String?)
        /// 没有任务目标,也没有 Vela 以外最近在前台的应用
        case none

        public var app: FrontmostApp? {
            if case .app(let app) = self { app } else { nil }
        }
    }

    private let recent: @Sendable () -> FrontmostApp?
    private let running: @Sendable (pid_t) -> FrontmostApp?

    /// - recent: Vela 以外最近在前台的应用(真机是 FrontmostTracker.effectiveFrontmost)
    /// - running: 按 pid 查运行中的应用(已退出 = nil;默认 NSRunningApplication)
    public init(recent: @escaping @Sendable () -> FrontmostApp?,
                running: (@Sendable (pid_t) -> FrontmostApp?)? = nil) {
        self.recent = recent
        self.running = running ?? Self.liveRunning
    }

    public func resolve(owner: pid_t? = nil) -> Resolution {
        if let owner { return running(owner).map(Resolution.app) ?? .exited(name: nil) }
        if let task = TaskTarget.current?.app {
            guard let live = running(task.pid) else { return .exited(name: task.name) }
            return .app(FrontmostApp(pid: live.pid, localizedName: live.localizedName ?? task.name, bundleID: live.bundleID))
        }
        return recent().map(Resolution.app) ?? .none
    }

    /// 确认门控用(终端回车等规则按它判)
    public var bundleID: String? { resolve().app?.bundleID }
    /// 状态块里的前台用
    public var name: String? { resolve().app?.localizedName }

    @Sendable static func liveRunning(_ pid: pid_t) -> FrontmostApp? {
        NSRunningApplication(processIdentifier: pid).flatMap { $0.isTerminated ? nil : FrontmostApp($0) }
    }
}
