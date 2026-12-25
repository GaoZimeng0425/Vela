import Foundation
import GRPCCore

/// 附件的账(全机一份):哪几件在传、哪几件传好了等着发,名额与总量够不够,什么时候作废(ADR-0036 第 7 节)。
/// 锁保护、都是同步的:发话在主线程上认领编号,上传在后台记账,两边不用互相等。文件在锁外删
final class RemoteUploads: @unchecked Sendable {
    /// 一次上传报上来的
    struct Request: Sendable, Equatable {
        let clientID: String
        let name: String
        /// 0 = 不知道
        let size: Int64
    }

    /// 传好等着发的一件
    struct Held: Sendable {
        let id: String
        let request: Request
        let pairing: String
        let bytes: Int64
        let stored: RemoteStoredAttachment
        let at: Date
    }

    enum Admission: Sendable {
        case started(UUID)
        /// 上一次其实传完了,只是手机没等到回执
        case finished(Held)
    }

    enum Claim: Sendable {
        case all([Held])
        case missing([String])
    }

    private struct Running {
        let request: Request
        let pairing: String
        /// 占的量:报了大小的一开始就占满,没报的收到多少算多少
        var bytes: Int64
        let abort: @Sendable (RPCError) -> Void
    }

    private let limits: RemoteUploadLimits
    private let now: @Sendable () -> Date
    private let remove: @Sendable (RemoteStoredAttachment) -> Void
    private let lock = NSLock()
    private var running: [UUID: Running] = [:]
    private var held: [String: Held] = [:]

    init(limits: RemoteUploadLimits, now: @escaping @Sendable () -> Date, remove: @escaping @Sendable (RemoteStoredAttachment) -> Void) {
        self.limits = limits
        self.now = now
        self.remove = remove
    }

    // MARK: - 上传

    /// 开始一次上传。`abort`:这次要被叫停时调(同一个编号又来了一次、停机)
    func begin(_ request: Request, pairing: String, abort: @escaping @Sendable (RPCError) -> Void) throws -> Admission {
        let (result, stale, replaced) = lock.withLock { () -> (Result<Admission, RPCError>, [Held], Running?) in
            // 全机同一时刻只有一份令牌有效:别的配对传的都没人能用了
            let stale = takeStale { $0.pairing != pairing }
            if let done = held.values.first(where: { $0.request.clientID == request.clientID }) {
                guard done.request == request else {
                    return (.failure(remoteRejection(.badRequest, detail: "同一个上传编号配了不同的文件")), stale, nil)
                }
                return (.success(.finished(done)), stale, nil)
            }
            let old = running.first { $0.value.request.clientID == request.clientID && $0.value.pairing == pairing }
            if let old { running[old.key] = nil }
            if let refusal = refusal(for: request) { return (.failure(refusal), stale, old?.value) }
            let ticket = UUID()
            running[ticket] = Running(request: request, pairing: pairing, bytes: request.size, abort: abort)
            return (.success(.started(ticket)), stale, old?.value)
        }
        replaced?.abort(remoteRejection(.uploadSuperseded, detail: "这个文件又开了一次上传,这一次作废"))
        stale.forEach { remove($0.stored) }
        return try result.get()
    }

    /// 又收到了一截(累计 `received` 字节)。已经被叫停的抛 `CancellationError`
    func advance(_ ticket: UUID, received: Int64) throws {
        try lock.withLock {
            guard let run = running[ticket] else { throw CancellationError() }
            guard received > run.bytes else { return }
            guard heldBytes - run.bytes + received <= limits.heldBytes else { throw spaceFull }
            running[ticket]?.bytes = received
        }
    }

    /// 传完了,换成等着发的一件。已经被叫停的抛 `CancellationError`
    func finish(_ ticket: UUID, stored: RemoteStoredAttachment, bytes: Int64) throws -> Held {
        try lock.withLock {
            guard let run = running.removeValue(forKey: ticket) else { throw CancellationError() }
            let item = Held(id: UUID().uuidString.lowercased(), request: run.request, pairing: run.pairing, bytes: bytes,
                            stored: stored, at: now())
            held[item.id] = item
            return item
        }
    }

    /// 没传成,名额让出来
    func drop(_ ticket: UUID) {
        lock.withLock { running[ticket] = nil }
    }

    /// 停机:在传的全部叫停;传好的留着,手机重连后还能发
    func abortAll(_ error: RPCError) {
        let all = lock.withLock {
            defer { running = [:] }
            return Array(running.values)
        }
        all.forEach { $0.abort(error) }
    }

    // MARK: - 发出与作废

    /// 随一句话认领:要么全给、从账上划掉,要么一件不动、说出哪几个用不了
    func claim(_ ids: [String], pairing: String) -> Claim {
        let (claim, stale) = lock.withLock { () -> (Claim, [Held]) in
            let stale = takeStale { _ in false }
            let missing = ids.filter { held[$0]?.pairing != pairing }
            guard missing.isEmpty else { return (.missing(missing), stale) }
            return (.all(ids.compactMap { held.removeValue(forKey: $0) }), stale)
        }
        stale.forEach { remove($0.stored) }
        return claim
    }

    /// 认领了却没发成:放回去
    func putBack(_ items: [Held]) {
        lock.withLock { items.forEach { held[$0.id] = $0 } }
    }

    /// 用户不要了。不认识的、已经发出的什么都不做
    func discard(_ id: String, pairing: String) {
        let item = lock.withLock { held[id]?.pairing == pairing ? held.removeValue(forKey: id) : nil }
        if let item { remove(item.stored) }
    }

    /// 到期的删掉
    func sweep() {
        lock.withLock { takeStale { _ in false } }.forEach { remove($0.stored) }
    }

    /// 在传几件、等着发几件(测试用)
    var counts: (running: Int, held: Int) { lock.withLock { (running.count, held.count) } }

    // MARK: - 锁里用的

    /// 从账上划掉作废的:到期的,加上 `also` 说的
    private func takeStale(also: (Held) -> Bool) -> [Held] {
        let at = now()
        let stale = held.values.filter { at.timeIntervalSince($0.at) >= limits.retention || also($0) }
        stale.forEach { held[$0.id] = nil }
        return stale
    }

    private var heldBytes: Int64 {
        running.values.reduce(0) { $0 + $1.bytes } + held.values.reduce(0) { $0 + $1.bytes }
    }

    private func refusal(for request: Request) -> RPCError? {
        if running.count >= limits.running {
            return remoteRejection(.tooManyRequests, detail: "同时在传的文件太多,等一会儿再传")
        }
        let fits = running.count + held.count < limits.heldFiles && heldBytes + request.size <= limits.heldBytes
        return fits ? nil : spaceFull
    }

    private var spaceFull: RPCError {
        remoteRejection(.attachmentSpaceFull, detail: "传好还没发的太多,先发掉或删掉一些")
    }
}
