import Foundation
import Synchronization

/// 一次运行用没用前台(ADR-0025 第 9 节):开始用时说一声,运行收尾时取走结果告诉用户。一次运行一份
public final class ForegroundUse: Sendable {
    public struct Ended: Sendable, Equatable {
        public let apps: [String]
        public let used: Bool
    }

    private struct State {
        var begun = false
        var used = false
        var apps: [String] = []
    }

    private let state = Mutex(State())
    private let onBegin: @Sendable () -> Void

    public init(onBegin: @escaping @Sendable () -> Void) {
        self.onBegin = onBegin
    }

    public func begin(_ app: String?) {
        let first = state.withLock { state in
            if let app, !state.apps.contains(app) { state.apps.append(app) }
            defer { state.begun = true }
            return !state.begun
        }
        if first { onBegin() }
    }

    /// 被拦下、没投递出去的不计
    public func finish(_ effect: ActionEffect?) {
        guard effect != .refused, effect != .rejected else { return }
        state.withLock { $0.used = true }
    }

    /// 没 begin 过为 nil;取走即清
    public func end() -> Ended? {
        state.withLock { state in
            guard state.begun else { return nil }
            let ended = Ended(apps: state.apps, used: state.used)
            state = State()
            return ended
        }
    }
}
