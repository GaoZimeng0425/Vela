import Foundation
import Synchronization

/// 一场对话里记下的同意与拒绝(ADR-0025 第 9 节)。换对话时清空、换一份新的:旧对话的任务手里还是旧的那份,之后的同意记在它自己那里,两边互不相见。
public final class ConversationApprovals: Sendable {
    public struct Entry: Sendable, Equatable {
        public let key: String
        public let scope: String
        public let allowed: Bool
    }

    private let state = Mutex<[Entry]>([])
    private let changed: @Sendable () -> Void

    public convenience init() {
        self.init(changed: {})
    }

    init(changed: @escaping @Sendable () -> Void) {
        self.changed = changed
    }

    /// 按记下的先后
    public var entries: [Entry] { state.withLock { $0 } }

    /// true = 同意过,false = 拒绝过,nil = 没记
    public func decision(for key: String) -> Bool? {
        state.withLock { entries in entries.first { $0.key == key }?.allowed }
    }

    public func remember(_ kinds: [GateClass], allowed: Bool) {
        state.withLock { entries in
            for kind in kinds {
                let entry = Entry(key: kind.key, scope: kind.scope, allowed: allowed)
                if let index = entries.firstIndex(where: { $0.key == kind.key }) {
                    entries[index] = entry
                } else {
                    entries.append(entry)
                }
            }
        }
        changed()
    }

    public func forget(_ key: String) {
        remove { $0.key == key }
    }

    public func forgetAll() {
        remove { _ in true }
    }

    func forgetAll(prefix: String) {
        remove { $0.key.hasPrefix(prefix) }
    }

    private func remove(where matches: (Entry) -> Bool) {
        let removed = state.withLock { entries in
            let before = entries.count
            entries.removeAll(where: matches)
            return entries.count != before
        }
        if removed { changed() }
    }
}

/// 哪场对话用哪份记忆:主 Agent 当前这场一份,派出去的任务绑着派它时的那份。
public final class ConversationBook: Sendable {
    private struct State {
        var current: ConversationApprovals
        var tasks: [String: ConversationApprovals] = [:]
    }

    private let listeners: Listeners
    private let state: Mutex<State>

    public init() {
        let listeners = Listeners()
        self.listeners = listeners
        state = Mutex(State(current: ConversationApprovals { listeners.notify() }))
    }

    /// 主 Agent 当前这场
    public var current: ConversationApprovals { state.withLock { $0.current } }

    /// 换对话:建新的,旧的清空
    public func startConversation() {
        let fresh = make()
        let old = state.withLock { state in
            let old = state.current
            state.current = fresh
            return old
        }
        old.forgetAll()
        listeners.notify() // 旧的本来就空也要说:「这场对话」换了一份
    }

    public func bind(_ taskID: String, to approvals: ConversationApprovals) {
        state.withLock { $0.tasks[taskID] = approvals }
    }

    public func unbind(_ taskID: String) {
        _ = state.withLock { $0.tasks.removeValue(forKey: taskID) }
    }

    /// 这件任务用哪一份;查不到(Webhook、定时直接起的)建一份空的并记下
    public func approvals(for taskID: String) -> ConversationApprovals {
        let fresh = make()
        return state.withLock { state in
            if let bound = state.tasks[taskID] { return bound }
            state.tasks[taskID] = fresh
            return fresh
        }
    }

    /// 所有还开着的对话里,去掉这个前缀的各类(MCP 重新加载时用)
    public func forgetAll(prefix: String) {
        let open = state.withLock { [$0.current] + Array($0.tasks.values) }
        open.forEach { $0.forgetAll(prefix: prefix) }
    }

    /// 任一份记忆变了、换了对话都调(在锁外)
    @discardableResult
    public func onChange(_ body: @escaping @Sendable () -> Void) -> UUID {
        listeners.add(body)
    }

    private func make() -> ConversationApprovals {
        ConversationApprovals { [listeners] in listeners.notify() }
    }

    private final class Listeners: Sendable {
        private let bodies = Mutex<[UUID: @Sendable () -> Void]>([:])

        func add(_ body: @escaping @Sendable () -> Void) -> UUID {
            let token = UUID()
            bodies.withLock { $0[token] = body }
            return token
        }

        func notify() {
            bodies.withLock { Array($0.values) }.forEach { $0() }
        }
    }
}
