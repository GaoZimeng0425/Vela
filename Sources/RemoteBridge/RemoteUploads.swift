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

    /// 要删的那件报的是哪种编号
    enum Target: Sendable {
        case attachment(String)
        case client(String)
    }

    enum Claim: Sendable {
        case all([Held])
        case missing([String])
    }

    /// 一次上传调用:一进来就登记(停机、换令牌才叫得停),文件信息到了才占名额
    private struct Call {
        let pairing: String
        let abort: @Sendable (RPCError) -> Void
        var request: Request?
        /// 占的量:报了大小的一开始就占满,没报的收到多少算多少
        var bytes: Int64 = 0
    }

    private let limits: RemoteUploadLimits
    private let now: @Sendable () -> Date
    private let remove: @Sendable (RemoteStoredAttachment) -> Void
    private let lock = NSLock()
    /// 现在有效的配对;nil = 没在听
    private var pairing: String?
    /// 登记着的都是现在这份配对的:换令牌那一刻别的都叫停了
    private var calls: [UUID: Call] = [:]
    private var held: [String: Held] = [:]

    init(limits: RemoteUploadLimits, now: @escaping @Sendable () -> Date, remove: @escaping @Sendable (RemoteStoredAttachment) -> Void) {
        self.limits = limits
        self.now = now
        self.remove = remove
    }

    // MARK: - 配对

    /// 现在认哪份配对。不是这一份的:在传的叫停,传好没发的删掉。
    /// nil = 没在听:在传的叫停、新来的不收,传好的留着——重新打开还是同一份配对,照样能发
    func setPairing(_ current: String?, stopping error: RPCError) {
        let stale = lock.withLock { () -> [Held] in
            pairing = current
            stop(error) { $0.pairing != current }
            return takeStale()
        }
        stale.forEach { remove($0.stored) }
    }

    // MARK: - 上传

    /// 一次上传进来了,还没收到文件信息。`abort`:这次要被叫停时调,在锁里调,不能回头碰账本
    func enter(pairing caller: String, abort: @escaping @Sendable (RPCError) -> Void) throws -> UUID {
        try lock.withLock {
            guard let pairing else { throw remoteRejection(.streamCancelled, detail: "Mac 没在监听,请重连") }
            guard caller == pairing else { throw remoteRejection(.unauthorized, detail: "令牌换过了,要重新配对") }
            let ticket = UUID()
            calls[ticket] = Call(pairing: caller, abort: abort)
            return ticket
        }
    }

    /// 这次上传走完了,成没成都调:名额让出来
    func leave(_ ticket: UUID) {
        lock.withLock { calls[ticket] = nil }
    }

    /// 文件信息到了,占一个名额。返回非 nil = 上一次其实传完了,只是手机没等到回执。已经被叫停的抛 `CancellationError`
    func begin(_ ticket: UUID, _ request: Request) throws -> Held? {
        let (result, stale) = lock.withLock { () -> (Result<Held?, any Error>, [Held]) in
            let stale = takeStale()
            return (Result { try admit(ticket, request) }, stale)
        }
        stale.forEach { remove($0.stored) }
        return try result.get()
    }

    /// 又收到了一截(累计 `received` 字节)。已经被叫停的抛 `CancellationError`
    func advance(_ ticket: UUID, received: Int64) throws {
        try lock.withLock {
            guard let call = calls[ticket] else { throw CancellationError() }
            guard received > call.bytes else { return }
            guard heldBytes - call.bytes + received <= limits.heldBytes else { throw spaceFull }
            calls[ticket]?.bytes = received
        }
    }

    /// 传完了,换成等着发的一件。已经被叫停的抛 `CancellationError`
    func finish(_ ticket: UUID, stored: RemoteStoredAttachment, bytes: Int64) throws -> Held {
        try lock.withLock {
            guard let call = calls.removeValue(forKey: ticket), let request = call.request else { throw CancellationError() }
            let item = Held(id: UUID().uuidString.lowercased(), request: request, pairing: call.pairing, bytes: bytes,
                            stored: stored, at: now())
            held[item.id] = item
            return item
        }
    }

    /// 停机:在传的全部叫停;传好的留着,手机重连后还能发
    func abortAll(_ error: RPCError) {
        lock.withLock { stop(error) { _ in true } }
    }

    // MARK: - 发出与作废

    /// 随一句话认领:要么全给、从账上划掉,要么一件不动、说出哪几个用不了
    func claim(_ ids: [String], pairing: String) -> Claim {
        let (claim, stale) = lock.withLock { () -> (Claim, [Held]) in
            let stale = takeStale()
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

    /// 用户不要了:在传的叫停,传好没发的删掉。不认识的、已经发出的、别的配对的什么都不做
    func discard(_ target: Target, pairing: String, stopping error: RPCError) {
        let items = lock.withLock { () -> [Held] in
            let items = held.values.filter { $0.pairing == pairing && Self.matches(target, id: $0.id, request: $0.request) }
            items.forEach { held[$0.id] = nil }
            stop(error) { $0.pairing == pairing && Self.matches(target, id: nil, request: $0.request) }
            return items
        }
        items.forEach { remove($0.stored) }
    }

    /// 到期的删掉
    func sweep() {
        lock.withLock { takeStale() }.forEach { remove($0.stored) }
    }

    /// 在传几件(文件信息到了的)、等着发几件(测试用)
    var counts: (running: Int, held: Int) { lock.withLock { (running, held.count) } }

    /// 进来了还没走完的调用,连没发文件信息的一起(测试用)
    var open: Int { lock.withLock { calls.count } }

    // MARK: - 锁里用的

    /// 占名额之前的几关
    private func admit(_ ticket: UUID, _ request: Request) throws -> Held? {
        guard calls[ticket] != nil else { throw CancellationError() }
        if let done = held.values.first(where: { $0.request.clientID == request.clientID }) {
            guard done.request == request else { throw remoteRejection(.badRequest, detail: "同一个上传编号配了不同的文件") }
            return done
        }
        stop(remoteRejection(.uploadSuperseded, detail: "这个文件又开了一次上传,这一次作废")) { $0.request?.clientID == request.clientID }
        if let refusal = refusal(for: request) { throw refusal }
        calls[ticket]?.request = request
        calls[ticket]?.bytes = request.size
        return nil
    }

    /// 叫停几次上传。在锁里就把原因告诉它:同一刻正要收尾的那一次看到自己不在账上时,得说得出为什么
    private func stop(_ error: RPCError, where matches: (Call) -> Bool) {
        for (ticket, call) in calls where matches(call) {
            calls[ticket] = nil
            call.abort(error)
        }
    }

    /// 从账上划掉作废的:到期的,别的配对传的(没在听时不看配对)
    private func takeStale() -> [Held] {
        let at = now()
        let stale = held.values.filter { at.timeIntervalSince($0.at) >= limits.retention || (pairing != nil && $0.pairing != pairing) }
        stale.forEach { held[$0.id] = nil }
        return stale
    }

    private static func matches(_ target: Target, id: String?, request: Request?) -> Bool {
        switch target {
        case .attachment(let wanted): id == wanted
        case .client(let wanted): request?.clientID == wanted
        }
    }

    private var running: Int { calls.values.count { $0.request != nil } }

    private var heldBytes: Int64 {
        calls.values.reduce(0) { $0 + $1.bytes } + held.values.reduce(0) { $0 + $1.bytes }
    }

    private func refusal(for request: Request) -> RPCError? {
        if running >= limits.running {
            return remoteRejection(.tooManyRequests, detail: "同时在传的文件太多,等一会儿再传")
        }
        let fits = running + held.count < limits.heldFiles && heldBytes + request.size <= limits.heldBytes
        return fits ? nil : spaceFull
    }

    private var spaceFull: RPCError {
        remoteRejection(.attachmentSpaceFull, detail: "传好还没发的太多,先发掉或删掉一些")
    }
}
