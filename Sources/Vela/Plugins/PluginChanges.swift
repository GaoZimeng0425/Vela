import Foundation
import Synchronization

/// 「插件变了」:每个订阅的各一条流;来不及取的几次并成一次
final class PluginChanges: Sendable {
    private let listeners = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    func stream() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        listeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.listeners.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }

    func send() {
        listeners.withLock { Array($0.values) }.forEach { $0.yield() }
    }
}
