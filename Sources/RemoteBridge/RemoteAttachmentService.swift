import Foundation
import GRPCCore
import RemoteBridgeProto
import Synchronization

/// 契约的附件服务(ADR-0036 第 7 节):收手机传来的文件、删没发出的、取缩略图。
/// 全机一份(同 ``RemoteConversationService``)。不在主线程上跑:块一到就写盘,内存里最多留一块。
/// 每次上传两个看门的跟着:太久没有新的一块、或被叫停(停机、断开、同一件又传了一次)就收尾;
/// 收尾等收块的那个任务停下、把半截文件删掉才返回
public final class RemoteAttachmentService: Vela_Remote_V1_AttachmentService.SimpleServiceProtocol, RemoteServiceLifecycle {
    private let source: any RemoteAttachmentSource
    private let limits: RemoteUploadLimits
    let uploads: RemoteUploads
    /// 正在取的缩略图有几张
    private let fetching = Mutex(0)

    public init(source: any RemoteAttachmentSource, limits: RemoteUploadLimits = RemoteUploadLimits(),
                now: @escaping @Sendable () -> Date = Date.init) {
        self.source = source
        self.limits = limits
        uploads = RemoteUploads(limits: limits, now: now, remove: { source.remove($0) })
    }

    // MARK: - Upload

    private typealias Messages = RPCAsyncSequence<Vela_Remote_V1_UploadRequest, any Error>

    public func upload(
        request: RPCAsyncSequence<Vela_Remote_V1_UploadRequest, any Error>,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_UploadReply {
        let failure = RemoteStreamFailure()
        let (aborted, stop) = AsyncStream.makeStream(of: Never.self)
        let abort: @Sendable (RPCError) -> Void = {
            failure.fail($0)
            stop.finish()
        }
        let ticket = try uploads.enter(pairing: Self.pairing(), abort: abort)
        defer { uploads.leave(ticket) }
        let pace = UploadPace()
        do {
            return try await withRPCCancellationHandler {
                try await withThrowingTaskGroup(of: Vela_Remote_V1_UploadReply?.self) { group in
                    defer { group.cancelAll() }
                    group.addTask { try await self.receive(request, ticket: ticket, pace: pace, context: context) }
                    group.addTask { try await pace.watch(idle: self.limits.idle, total: self.limits.total) }
                    group.addTask {
                        for await _ in aborted {}
                        throw CancellationError() // 为什么停写在 failure 里
                    }
                    while let reply = try await group.next() {
                        if let reply { return reply }
                    }
                    throw CancellationError()
                }
            } onCancelRPC: {
                abort(remoteRejection(.streamCancelled, detail: "客户端断开或服务端停机"))
            }
        } catch {
            throw failure.error ?? Self.rejection(for: error)
        }
    }

    /// 收一件:头 → 块 → 收好。半路出了任何错,写了一半的删掉再抛
    private func receive(_ messages: Messages, ticket: UUID, pace: UploadPace,
                         context: ServerContext) async throws -> Vela_Remote_V1_UploadReply {
        var iterator = messages.makeAsyncIterator()
        guard case .header(let header)? = try await iterator.next()?.part else { throw Self.bad("第一条要是文件信息") }
        let request = try Self.request(from: header, limits: limits)
        if let done = try uploads.begin(ticket, request) { return Self.reply(done) }
        var file: (any RemoteAttachmentFile)?
        do {
            let opened = try source.begin(name: header.name, mimeType: header.mimeType)
            file = opened
            var received: Int64 = 0
            while let message = try await iterator.next() {
                guard case .chunk(let chunk)? = message.part else { throw Self.bad("文件信息之后只能是文件内容") }
                guard !chunk.isEmpty, chunk.count <= limits.chunkBytes else { throw Self.bad("一块的大小不对") }
                received += Int64(chunk.count)
                guard received <= limits.fileBytes else { throw Self.tooLarge(limits) }
                guard request.size == 0 || received <= request.size else { throw Self.bad("文件在传的时候变了,重新选一次") }
                try uploads.advance(ticket, received: received)
                try opened.write(chunk)
                pace.step()
            }
            // 断开也会让收块的循环走完:没有正常收尾的不算传完
            guard !Task.isCancelled, !context.cancellation.isCancelled else { throw CancellationError() }
            guard received > 0 else { throw Self.bad("这个文件是空的") }
            guard request.size == 0 || received == request.size else { throw Self.bad("文件没传完整,重新传一次") }
            let held = try uploads.finish(ticket, stored: opened.finish(), bytes: received)
            sweepLater()
            return Self.reply(held)
        } catch {
            file?.discard()
            throw error
        }
    }

    /// 到期那一刻来扫一遍:没有新的调用进来,也要按时删
    private func sweepLater() {
        let wait = limits.retention + 1
        Task { [weak uploads] in
            try? await Task.sleep(for: .seconds(wait))
            uploads?.sweep()
        }
    }

    // MARK: - Discard、Thumbnail

    public func discard(request: Vela_Remote_V1_DiscardRequest, context: ServerContext) async throws -> Vela_Remote_V1_DiscardReply {
        let target: RemoteUploads.Target = switch request.target {
        case .attachmentID(let id): .attachment(id)
        case .clientUploadID(let id): .client(id)
        case nil: throw Self.bad("没说要删哪一个")
        }
        uploads.discard(target, pairing: try Self.pairing(), stopping: remoteRejection(.uploadSuperseded, detail: "这个文件不要了"))
        return Vela_Remote_V1_DiscardReply()
    }

    public func thumbnail(request: Vela_Remote_V1_ThumbnailRequest,
                          context: ServerContext) async throws -> Vela_Remote_V1_ThumbnailReply {
        _ = try Self.pairing()
        let admitted = fetching.withLock { count in
            guard count < limits.thumbnails else { return false }
            count += 1
            return true
        }
        guard admitted else { throw remoteRejection(.tooManyRequests, detail: "同时在取的缩略图太多,等一会儿再取") }
        defer { fetching.withLock { $0 -= 1 } }
        let edge = request.maxEdge <= 0 ? limits.defaultEdge : min(Int(request.maxEdge), limits.maxEdge)
        guard Self.isWellFormed(request.thumbnailID), let jpeg = await source.thumbnail(id: request.thumbnailID, maxEdge: edge) else {
            throw remoteRejection(.thumbnailUnavailable, detail: "这张图的缩略图取不到")
        }
        return .with { $0.jpeg = jpeg }
    }

    // MARK: - 随一句话发出(对话服务用)

    /// 认领一句话带的附件,要么全给要么抛
    func claim(_ ids: [String]) throws -> [RemoteUploads.Held] {
        guard !ids.isEmpty else { return [] }
        guard ids.count <= limits.perMessage, Set(ids).count == ids.count, ids.allSatisfy(Self.isWellFormed) else {
            throw Self.bad("一句最多带 \(limits.perMessage) 个附件,不能重复")
        }
        switch uploads.claim(ids, pairing: try Self.pairing()) {
        case .all(let items): return items
        case .missing(let missing):
            throw remoteRejection(.attachmentUnavailable, detail: "有 \(missing.count) 个附件过期了,要重新传",
                                  metadata: ["attachment_ids": missing.joined(separator: ",")])
        }
    }

    // MARK: - 停机

    /// 在传的以 `UNAVAILABLE`(stream_cancelled)收尾;传好的留着。幂等
    public func shutdown() {
        uploads.abortAll(remoteRejection(.streamCancelled, detail: "服务端停机,请重连"))
    }

    /// 旧配对传的全部作废;没在听时不收新的
    func pairingChanged(to pairing: String?) {
        uploads.setPairing(pairing, stopping: remoteRejection(.streamCancelled, detail: "Mac 换了令牌或关了监听,请重连"))
    }

    // MARK: - 参数与错

    /// 拦截器没设上就是没过鉴权,不收
    private static func pairing() throws -> String {
        guard let pairing = RemoteCaller.pairing else { throw remoteRejection(.unauthorized, detail: "令牌缺失或不对") }
        return pairing
    }

    /// 手机报的编号的样子:ASCII 字母、数字、连字符、下划线,1–64 个
    static func isWellFormed(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x5F
        }
    }

    private static func request(from header: Vela_Remote_V1_UploadHeader, limits: RemoteUploadLimits) throws -> RemoteUploads.Request {
        guard isWellFormed(header.clientUploadID) else { throw bad("上传编号的格式不对") }
        // 名字收拾时会截短,这里只挡离谱的
        guard header.name.utf8.count <= 4_096, header.mimeType.utf8.count <= 255 else { throw bad("文件名太长") }
        guard header.sizeBytes >= 0 else { throw bad("文件大小不对") }
        guard header.sizeBytes <= limits.fileBytes else { throw tooLarge(limits) }
        return RemoteUploads.Request(clientID: header.clientUploadID, name: header.name, size: header.sizeBytes)
    }

    private static func reply(_ held: RemoteUploads.Held) -> Vela_Remote_V1_UploadReply {
        .with {
            $0.attachmentID = held.id
            $0.name = held.stored.name
            $0.kind = held.stored.isImage ? .image : .file
        }
    }

    private static func bad(_ detail: String) -> RPCError { remoteRejection(.badRequest, detail: detail) }

    private static func tooLarge(_ limits: RemoteUploadLimits) -> RPCError {
        remoteRejection(.attachmentTooLarge, detail: "超过 \(limits.fileBytes / 1_048_576) MB,传不了")
    }

    /// 写盘之类的错:系统的报错原文里有路径,不带出去
    private static func rejection(for error: any Error) -> RPCError {
        if let error = error as? RPCError { return error }
        if error is CancellationError { return remoteRejection(.streamCancelled, detail: "上传断了,请重传") }
        let full = (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC
        return remoteRejection(.internal, detail: full ? "Mac 的磁盘满了,没存下" : "Mac 上没存下这个文件")
    }
}

/// 一次上传的快慢:多久没有新的一块、总共传了多久
private final class UploadPace: Sendable {
    private let startedAt = ContinuousClock.now
    private let steppedAt = Mutex(ContinuousClock.now)

    /// 又收下了一块
    func step() { steppedAt.withLock { $0 = .now } }

    /// 守着,到点抛 `upload_stalled`;不会自己正常返回
    func watch(idle: Duration, total: Duration) async throws -> Vela_Remote_V1_UploadReply? {
        while true {
            let deadline = min(steppedAt.withLock { $0 } + idle, startedAt + total)
            guard ContinuousClock.now < deadline else { throw remoteRejection(.uploadStalled, detail: "传得太慢,断开了,请重传") }
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    }
}
