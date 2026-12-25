import Foundation
import Synchronization

/// 一场对话里记下的同意与拒绝(ADR-0025 第 9 节)。关掉后不再读写:旧对话的任务碰不到新对话的同意。
public final class ConversationApprovals: Sendable {
    public struct Entry: Sendable, Equatable {
        public let key: String
        public let scope: String
        public let allowed: Bool
    }

    private struct State {
        var entries: [Entry] = []
        var closed = false
    }

    // 「关没关」与读写在同一把锁里
    private let state = Mutex(State())
    private let changed: @Sendable () -> Void

    public convenience init() {
        self.init(changed: {})
    }

    init(changed: @escaping @Sendable () -> Void) {
        self.changed = changed
    }

    /// 按记下的先后
    public var entries: [Entry] { state.withLock { $0.entries } }

    /// true = 同意过,false = 拒绝过,nil = 没记(或已关)
    public func decision(for key: String) -> Bool? {
        state.withLock { state in
            state.closed ? nil : state.entries.first { $0.key == key }?.allowed
        }
    }

    /// 记下;已关返回 false、不写
    @discardableResult
    public func remember(_ kinds: [GateClass], allowed: Bool) -> Bool {
        let written = state.withLock { state in
            guard !state.closed else { return false }
            for kind in kinds {
                let entry = Entry(key: kind.key, scope: kind.scope, allowed: allowed)
                if let index = state.entries.firstIndex(where: { $0.key == kind.key }) {
                    state.entries[index] = entry
                } else {
                    state.entries.append(entry)
                }
            }
            return true
        }
        if written { changed() }
        return written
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

    public func close() {
        state.withLock {
            $0.closed = true
            $0.entries = []
        }
        changed()
    }

    private func remove(where matches: (Entry) -> Bool) {
        let removed = state.withLock { state in
            let before = state.entries.count
            state.entries.removeAll(where: matches)
            return state.entries.count != before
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

    /// 换对话:建新的、关旧的
    public func startConversation() {
        let fresh = make()
        let old = state.withLock { state in
            let old = state.current
            state.current = fresh
            return old
        }
        old.close()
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
