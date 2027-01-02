import Foundation

/// 屏幕占用登记:全机同一时刻只归一个 Agent 用(ADR-0024 4.2 第 5 条,2026-12-24 起主 Agent 也算在内)。
/// 会动屏幕的干活任务由任务池从开工占到结束;开工不占的(主 Agent)在一轮里第一次动屏幕时占、这一轮结束就放。
/// 放开时通知订阅方(任务池据此看一遍队列)。全在主线程上,不上锁。
@MainActor
public final class ScreenOccupancy {
    public struct Holder: Sendable, Equatable {
        /// 任务号,或主 Agent 的 id
        public let id: String
        /// 给别的 Agent 看的说法:是谁在用
        public let label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public enum Claim: Equatable, Sendable {
        /// 这次占上的:占的人负责放
        case acquired
        /// 本来就是自己的(任务池开工时占过)
        case alreadyHeld
        /// 别人在用
        case busy(Holder)
        /// 屏幕锁着:谁都用不了,原来占着的也是(ADR-0073 决定 11)
        case locked
    }

    public private(set) var holder: Holder?
    private var watchers: [@MainActor () -> Void] = []

    private let lockProbe: @Sendable () -> Bool

    /// `isLocked`:现读锁屏状态;读不出要返回 false(只在明确读到锁着时拦)。不接的(测试)一律没锁
    public nonisolated init(isLocked: @escaping @Sendable () -> Bool = { false }) {
        lockProbe = isLocked
    }

    public var isLocked: Bool { lockProbe() }

    /// 锁上或解开了:订阅方(任务池)看一遍队列。重复调不碍事
    public func lockChanged() {
        for watcher in watchers { watcher() }
    }

    public func claim(_ claimant: Holder) -> Claim {
        guard !isLocked else { return .locked }
        guard let holder else {
            self.holder = claimant
            return .acquired
        }
        return holder.id == claimant.id ? .alreadyHeld : .busy(holder)
    }

    /// 只有占着的那一方放得掉;不是它的什么都不做
    public func release(id: String) {
        guard holder?.id == id else { return }
        holder = nil
        for watcher in watchers { watcher() }
    }

    public func onRelease(_ watcher: @escaping @MainActor () -> Void) {
        watchers.append(watcher)
    }
}
