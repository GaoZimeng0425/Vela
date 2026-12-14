import Combine
import EventCore
import Foundation
import TaskBoard
import Testing

/// 测试里等异步结果的确定性写法:被等的那几样东西一变就发信号,每来一次信号重查一次条件。
/// 不看墙钟、不设时限——条件成立前一直等,判断对错不依赖调度快慢;万一挂死,由套件的 `.timeLimit` 兜底:
/// 时限到了任务被取消,等待随即醒来、在调用处记一条失败并抛 CancellationError,不会一直挂着,测试也不再往下走。
/// 不漏信号:查条件与登记等待在主线程的同一段同步代码里;别处的变化先落地、再切到主线程发信号,
/// 所以变化要么在查条件之前(查得到),要么之后(叫得醒)。信号源要在被等的变化发生之前接上(建测试环境时)。
@MainActor
final class ChangeSignal {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var watchers: [Task<Void, Never>] = []
    private var subscriptions: [AnyCancellable] = []

    nonisolated init() {}

    /// 任何线程都能调:切到主线程叫醒在等的
    nonisolated func fire() {
        Task { @MainActor in self.wake() }
    }

    /// 等到条件成立
    func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        while !condition() {
            if Task.isCancelled {
                Issue.record("等的条件还没成立就被取消了(多半是超过了套件时限)", sourceLocation: sourceLocation)
                throw CancellationError()
            }
            // 取消时发一次信号把自己叫醒(fire 切到主线程,排在这段同步代码之后,登记过的等待一定叫得到)
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiters.append($0) }
            } onCancel: {
                self.fire()
            }
        }
    }

    /// 看板上任何一张卡变了(列、经手、步骤……)
    func watch(_ board: TaskLedger) {
        let changes = board.cardChanges()
        watchers.append(Task { [weak self] in
            for await _ in changes { self?.fire() }
        })
    }

    /// 日志库每提交一次写入(收下事件、记已取 / 出错)
    func watch(_ store: EventStore) {
        let changes = store.changes()
        watchers.append(Task { [weak self] in
            for await _ in changes { self?.fire() }
        })
    }

    /// 一个发布者(`@Published` 的值、`objectWillChange`)每发一次。willSet 时发的,信号切到主线程时值已经落地
    func watch<P: Publisher>(_ publisher: P) where P.Failure == Never {
        subscriptions.append(publisher.sink { [weak self] _ in self?.fire() })
    }

    private func wake() {
        let ready = waiters
        waiters = []
        ready.forEach { $0.resume() }
    }

    deinit {
        watchers.forEach { $0.cancel() }
    }
}

/// 包一层的事件节点:里面那个处理完一条(返回或抛错)就发信号,并记下处理了几条、抛过哪些错。
/// 测试据此等「节点收下了」,不去轮询日志库里的投递状态
final class SignallingNode: EventNode, @unchecked Sendable {
    let inner: any EventNode
    private let signal: ChangeSignal
    private let lock = NSLock()
    private var handled: [String] = []
    private var errors: [String] = []

    init(_ inner: any EventNode, signal: ChangeSignal) {
        self.inner = inner
        self.signal = signal
    }

    var id: String { inner.id }
    /// 处理完的事件类型(按先后;抛错的也算)
    var handledTypes: [String] { lock.withLock { handled } }
    /// 抛出的错误(写法同事件中心记进投递记录的原因)
    var failures: [String] { lock.withLock { errors } }

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        defer { signal.fire() }
        do {
            try await inner.handle(event, emit: emit)
            lock.withLock { handled.append(event.type) }
        } catch {
            lock.withLock {
                handled.append(event.type)
                errors.append("\(error)")
            }
            throw error
        }
    }
}
