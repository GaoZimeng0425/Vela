import Foundation

// 循环的事件实例与 22 个事件(ADR-0028):循环往外只有一个口——每个点、每种播报都往同一个实例发一次,
// 有没有人接都照发。功能各写成一个挂钩,按事件的类型挂上来;循环不认识任何一个挂钩。
// 这里的事件是循环自己的,与 EventHub 的事件、模型事件(`ModelEvent`)不是一回事。

// MARK: - 事件与结论

/// 循环的事件:每个事件是一个类型,只说两件事——挂钩对它回什么结论、它固定的名字。
/// 给结论、改写、加话的事件,`Reply` 是一个结论类型(符合 `LoopReply`);只通知的点与八种播报,`Reply` 是 `Void`。
public protocol LoopEvent: Sendable {
    associatedtype Reply
    /// 固定的名字:日志、会话记录用;外部挂钩(MCP 的钩子)按它挂上来(ADR-0028 第 12 节)
    static var name: String { get }
    /// 载荷的 JSON:交给外部挂钩的输入(`HookWire`),顶层就是载荷的各字段。默认空对象;循环还在发的事件各自给(`LoopExternal.swift`)
    var hookInput: JSONValue { get }
    /// 把一个结论并进事件:改写类的事件实现它,下一个挂钩看到的就是前一个改过的;其余原样
    func amended(by reply: Reply) -> Self
}

extension LoopEvent {
    public var hookInput: JSONValue { .object([:]) }
    public func amended(by reply: Reply) -> Self { self }
}

/// 挂钩对一个事件的结论。多个挂钩的结论怎么合,写在事件实例里(ADR-0028 第 4 节「多个挂钩怎么合」):
/// 给结论的认第一个不是「没意见」的,后面的不再问;改写、加话的全跑,按注册的先后往后传。
public protocol LoopReply: Sendable, Equatable {
    /// 没意见:没人挂、或都只给了没意见时,循环拿到的就是它
    static var noOpinion: Self { get }
    /// 这个结论把问题定了:是,后面的挂钩不再问
    var closes: Bool { get }
    /// 后面的结论并上来。默认后面的盖前面的(改写类:每个挂钩看到的是前一个改过的,交回的是改完的整个值);
    /// 分项的类型自己按项合(`RequestControls`、`ResultEdit`),加话类的接起来
    func merging(_ later: Self) -> Self
    /// 记下是哪个挂钩给的;要留痕的结论实现它(追加的条目带挂钩名)
    func attributed(to hook: String) -> Self
}

extension LoopReply {
    public var closes: Bool { false }
    public func merging(_ later: Self) -> Self { later == Self.noOpinion ? self : later }
    public func attributed(to hook: String) -> Self { self }
}

/// 给结论的:不是「没意见」就把问题定了,后面的挂钩不再问。
public protocol LoopVerdict: LoopReply {}

extension LoopReply where Self: LoopVerdict {
    public var closes: Bool { self != Self.noOpinion }
}

/// 挂钩自己抛了错:循环按出错收尾,原因里写明是哪个挂钩(ADR-0028 第 1 节第 12 条)
public struct LoopHookFailure: Error {
    /// 挂钩注册时给的名字
    public let hook: String
    /// 挂在哪个事件上
    public let event: String
    public let underlying: any Error
}

// MARK: - 事件实例

/// 事件实例(ADR-0028):每个 Agent 一个、长住——主 Agent 一个,跨轮不重建;干活的每个任务新建一个。
/// 挂钩按事件的类型注册,运行中随时能挂能摘,下一次调用生效;摘靠注册时拿到的凭据。
/// 接的人按注册的先后、一个等完再发下一个;谁先注册谁先收到,所以要「落盘要先于界面」就把会话记录排在最前面。
/// 自带锁,并发安全。
public final class LoopEvents: @unchecked Sendable {
    /// 一次注册的凭据:要摘的时候 `remove()`。实例已经不在了(干活 Agent 的实例随任务结束)就什么都不做
    public struct Handle: Sendable {
        private weak var events: LoopEvents?
        private let id: UUID
        private let type: ObjectIdentifier

        init(events: LoopEvents, id: UUID, type: ObjectIdentifier) {
            self.events = events
            self.id = id
            self.type = type
        }

        /// 摘掉:从下一次调用起不再调这个挂钩;摘两次不出事
        public func remove() { events?.remove(id, of: type) }
    }

    /// 一个挂上来的闭包
    private struct Registration {
        let id: UUID
        /// 挂钩的名字:出错原因与日志用
        let hook: String
        /// 类型擦除后的一次调用:只通知的事件交回 nil
        let call: @Sendable (any LoopEvent) async throws -> any LoopReply?
    }

    private let lock = NSLock()
    private var handlers: [ObjectIdentifier: [Registration]] = [:]
    private var live: Set<UUID> = []

    public init() {}

    /// 注册:给结论、改写、加话的事件,闭包交回结论。`hook` 是这个挂钩的名字,出错原因里写它
    @discardableResult
    public func on<Reply: LoopReply, E: LoopEvent>(
        _ hook: String, _ handler: @escaping @Sendable (E) async throws -> Reply
    ) -> Handle where E.Reply == Reply {
        let call: @Sendable (any LoopEvent) async throws -> any LoopReply? = { box in
            guard let event = box as? E else { return nil }
            return try await handler(event)
        }
        return insert(ObjectIdentifier(E.self), hook: hook, call: call)
    }

    /// 注册:只通知的事件,闭包不交回结论
    @discardableResult
    public func on<E: LoopEvent>(
        _ hook: String, _ handler: @escaping @Sendable (E) async throws -> Void
    ) -> Handle where E.Reply == Void {
        let call: @Sendable (any LoopEvent) async throws -> any LoopReply? = { box in
            guard let event = box as? E else { return nil }
            try await handler(event)
            return nil
        }
        return insert(ObjectIdentifier(E.self), hook: hook, call: call)
    }

    private func insert(_ type: ObjectIdentifier, hook: String, call: @escaping @Sendable (any LoopEvent) async throws -> any LoopReply?) -> Handle {
        let id = UUID()
        lock.withLock {
            handlers[type, default: []].append(Registration(id: id, hook: hook, call: call))
            live.insert(id)
        }
        return Handle(events: self, id: id, type: type)
    }

    private func remove(_ id: UUID, of type: ObjectIdentifier) {
        lock.withLock {
            handlers[type]?.removeAll { $0.id == id }
            live.remove(id)
        }
    }

    private func snapshot(_ type: ObjectIdentifier) -> [Registration] {
        lock.withLock { handlers[type] ?? [] }
    }

    private func isLive(_ id: UUID) -> Bool {
        lock.withLock { live.contains(id) }
    }

    /// 某个事件上挂了哪些挂钩,按注册先后。注册的先后决定收到的先后(落盘要先于界面靠它),排查时看一眼
    public func hookNames<E: LoopEvent>(for type: E.Type) -> [String] {
        snapshot(ObjectIdentifier(type)).map(\.hook)
    }

    /// 事件调用(只通知的):按注册先后一个等完再发下一个
    public func emit<E: LoopEvent>(_ event: E) async throws where E.Reply == Void {
        for asked in snapshot(ObjectIdentifier(E.self)) where isLive(asked.id) {
            _ = try await fire(asked, event)
        }
    }

    /// 事件调用(有结论的):合的规矩在这里(ADR-0028 第 4 节)。
    /// 按注册先后问;给了定论的就停,交回的结论里带着前面并上来的;改写、加话的全跑,
    /// 后面的看到的是前一个改过的。没人挂、都没意见,交回「没意见」
    public func emit<Reply: LoopReply, E: LoopEvent>(_ event: E) async throws -> Reply where E.Reply == Reply {
        var reply = Reply.noOpinion
        var seen = event
        for asked in snapshot(ObjectIdentifier(E.self)) {
            guard isLive(asked.id) else { continue }
            guard let given = try await fire(asked, seen) as? Reply, given != Reply.noOpinion else { continue }
            let attributed = given.attributed(to: asked.hook)
            if attributed.closes { return reply.merging(attributed) }
            reply = reply.merging(attributed)
            seen = seen.amended(by: attributed)
        }
        return reply
    }

    /// 真调之前再认一次还在不在:发出中途被摘掉的,这一回剩下的也不再调。挂钩抛的错包一层,带上它的名字。
    /// 停止时挂钩等的东西被打断(`CancellationError`):照旧按打断收尾,不算挂钩出错
    private func fire<E: LoopEvent>(_ asked: Registration, _ event: E) async throws -> any LoopReply? {
        do {
            return try await asked.call(event)
        } catch let cancelled as CancellationError {
            throw cancelled
        } catch {
            throw LoopHookFailure(hook: asked.hook, event: E.name, underlying: error)
        }
    }
}
