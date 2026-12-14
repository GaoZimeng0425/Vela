import Foundation

/// 只读的变更通知:多个订阅方各拿一条流,每发一次各推一份;缓冲方式由发送方定(默认不设上限,订阅方慢也不丢;
/// 只要「变了」的可以只留最新一次)。
/// 订阅方取消(或丢掉流)即注销,不留残留;发通知的一方释放时各条流结束。
/// 只是「变了」的通知,不改任何读写:收到后由订阅方自己去读现状。
public final class ChangeBroadcast<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [Int: AsyncStream<Element>.Continuation] = [:]
    private var nextID = 0
    private let buffering: AsyncStream<Element>.Continuation.BufferingPolicy

    public init(buffering: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded) {
        self.buffering = buffering
    }

    /// 订阅:之后每发一次推一份(订阅之前发的不补)
    public func subscribe() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: buffering)
        let id = lock.withLock { () -> Int in
            defer { nextID += 1 }
            subscribers[nextID] = continuation
            return nextID
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// 发一次:推给此刻在订阅的每一方(锁外推,订阅方的回调不会卡住发送方的锁)
    public func send(_ element: Element) {
        let listeners = lock.withLock { Array(subscribers.values) }
        listeners.forEach { $0.yield(element) }
    }

    /// 在订阅的条数(测试查注销用)
    var subscriberCount: Int { lock.withLock { subscribers.count } }

    deinit {
        subscribers.values.forEach { $0.finish() }
    }
}
