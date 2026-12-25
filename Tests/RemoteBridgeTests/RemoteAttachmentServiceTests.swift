import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridgeProto
import Testing
import TestWaits
@testable import RemoteBridge

/// 附件服务(真服务端 + 真客户端,只绑回环;ADR-0036 第 7 节):传成、断在一半、超长、与头里报的不符、名额与总量、
/// 重传、作废、停机,以及随一句话发出时的认领与去重
@Suite("附件服务", .timeLimit(.minutes(2)))
struct RemoteAttachmentServiceTests {
    typealias Uploads = Vela_Remote_V1_AttachmentService.Client<HTTP2ClientTransport.Posix>
    typealias Chats = Vela_Remote_V1_ConversationService.Client<HTTP2ClientTransport.Posix>

    // MARK: - 传

    @Test("传成:内容按次序写下,回编号、收拾过的名字与种类;令牌不对的一个字节都不收")
    func uploads() async throws {
        try await withRig { rig in
            let reply = try await rig.upload(name: "IMG_1.jpg", chunks: [Data([1, 2]), Data([3])])
            #expect(reply.name == "收:IMG_1.jpg" && reply.kind == .image && !reply.attachmentID.isEmpty)
            #expect(rig.files.contents == ["收:IMG_1.jpg": Data([1, 2, 3])])
            #expect(rig.service.uploads.counts == (0, 1))

            await rig.expect("unauthenticated unauthorized") { try await rig.upload(name: "b.jpg", chunks: [Data([1])], token: "错的") }
            #expect(rig.files.contents.count == 1)
        }
    }

    @Test("与头里报的不符、超长、空文件、块太大、没有头:都拒,不留半截、不占名额")
    func rejectsBadContent() async throws {
        var limits = RemoteUploadLimits()
        limits.fileBytes = 1_000
        limits.chunkBytes = 400
        try await withRig(limits: limits) { rig in
            let block = Data(count: 400)
            let cases: [(String, Int64, [Data])] = [
                ("invalidArgument bad_request", 10, [Data(count: 11)]), // 比报的多
                ("invalidArgument bad_request", 10, [Data(count: 9)]), // 比报的少
                ("invalidArgument bad_request", 0, []), // 空的
                ("invalidArgument bad_request", 0, [Data(count: 401)]), // 一块太大
                ("invalidArgument bad_request", 0, [Data([1]), Data()]), // 空块
                ("invalidArgument bad_request", -1, [Data([1])]),
                ("invalidArgument attachment_too_large", 1_001, [block]), // 头里就超了
                ("invalidArgument attachment_too_large", 0, [block, block, block]), // 没报大小,传着传着超了
            ]
            for (expected, size, chunks) in cases {
                await rig.expect(expected) { try await rig.upload(size: size, chunks: chunks) }
            }
            await rig.expect("invalidArgument bad_request") { try await rig.upload(id: "../x", chunks: [block]) }
            await rig.expect("invalidArgument bad_request") { try await rig.upload(name: String(repeating: "长", count: 2_000), chunks: [block]) }
            await rig.expect("invalidArgument bad_request") { try await rig.uploadWithoutHeader() }
            #expect(rig.files.contents.isEmpty)
            #expect(rig.service.uploads.counts == (0, 0))
        }
    }

    @Test("断在一半(网断了、手机取消了):半截删掉,名额让出来;同一个编号从头再传能成")
    func cutHalfway() async throws {
        try await withRig { rig in
            // 没报大小、线直接断掉:不能把收到的半截当成传完了
            let relay = try CuttableRelay(to: rig.port)
            #expect(await TestWaits.until { relay.port != nil })
            let port = try #require(relay.port)
            let lost = Task { try await Self.withClient(port: port) { try await rig.over($0).hang(id: "photo-1").value } }
            #expect(await TestWaits.until { rig.files.contents.values.first?.count == 3 })
            relay.cut()
            #expect(await TestWaits.until { rig.files.contents.isEmpty && rig.service.uploads.counts == (0, 0) })
            lost.cancel()

            let cancelled = rig.hang(id: "photo-1", size: 10)
            #expect(await TestWaits.until { rig.files.contents.values.first?.count == 3 })
            cancelled.cancel()
            #expect(await TestWaits.until { rig.files.contents.isEmpty && rig.service.uploads.counts == (0, 0) })

            let again = try await rig.upload(id: "photo-1", chunks: [Data([1, 2, 3, 4])])
            #expect(!again.attachmentID.isEmpty && rig.files.contents.values.first?.count == 4)
        }
    }

    @Test("太久没有新的一块:以 upload_stalled 断开,不留半截")
    func stalls() async throws {
        var limits = RemoteUploadLimits()
        limits.idle = .milliseconds(300)
        try await withRig(limits: limits) { rig in
            let stuck = rig.hang(id: "slow")
            await rig.expect("unavailable upload_stalled") { try await TestWaits.result(stuck, within: .seconds(20)) }
            #expect(rig.files.contents.isEmpty && rig.service.uploads.counts == (0, 0))
        }
    }

    @Test("一点一点挤:一直有新的块,到了总时限也断")
    func totalLimit() async throws {
        var limits = RemoteUploadLimits()
        limits.total = .milliseconds(500)
        try await withRig(limits: limits) { rig in
            let slow = rig.hang(id: "drip", dripping: true)
            await rig.expect("unavailable upload_stalled") { try await TestWaits.result(slow, within: .seconds(20)) }
            #expect(rig.files.contents.isEmpty)
        }
    }

    // MARK: - 重传与名额

    @Test("重传:其实传完了的直接回原编号、不再收;名字或大小变了的拒;旧的还挂着就作废它")
    func retries() async throws {
        try await withRig { rig in
            let first = try await rig.upload(id: "a", chunks: [Data([1, 2])])
            let again = try await rig.upload(id: "a", chunks: [Data([1, 2])])
            #expect(again.attachmentID == first.attachmentID && rig.files.opened == 1)
            await rig.expect("invalidArgument bad_request") { try await rig.upload(id: "a", name: "别的.jpg", chunks: [Data([1, 2])]) }

            let old = rig.hang(id: "b")
            #expect(await TestWaits.until { rig.service.uploads.counts.running == 1 && rig.files.opened == 2 })
            _ = try await rig.upload(id: "b", chunks: [Data([9])])
            await rig.expect("aborted upload_superseded") { try await TestWaits.result(old, within: .seconds(20)) }
            #expect(rig.service.uploads.counts == (0, 2) && rig.files.contents.count == 2)
        }
    }

    @Test("同时在传的有上限:超出的 too_many_requests;对话流与发话不受影响")
    func runningLimit() async throws {
        var limits = RemoteUploadLimits()
        limits.running = 2
        try await withRig(limits: limits) { rig in
            let hung = ["a", "b"].map { rig.hang(id: $0) }
            defer { hung.forEach { $0.cancel() } }
            #expect(await TestWaits.until { rig.service.uploads.counts.running == 2 })
            await rig.expect("resourceExhausted too_many_requests") { try await rig.upload(chunks: [Data([1])]) }
            try await rig.send("照常能说话")
            #expect(await rig.chat.sent == ["照常能说话"])
        }
    }

    @Test("传好没发的有上限(个数、总量,没报大小的边收边算);删掉一个就又能传")
    func heldLimit() async throws {
        var limits = RemoteUploadLimits()
        limits.heldFiles = 2
        limits.heldBytes = 1_000
        try await withRig(limits: limits) { rig in
            let full = "resourceExhausted attachment_space_full"
            let first = try await rig.upload(chunks: [Data(count: 600)])
            await rig.expect(full) { try await rig.upload(size: 401, chunks: [Data(count: 401)]) }
            await rig.expect(full) { try await rig.upload(size: 0, chunks: [Data(count: 300), Data(count: 300)]) }
            _ = try await rig.upload(chunks: [Data(count: 400)])
            await rig.expect(full) { try await rig.upload(chunks: [Data(count: 1)]) }
            try await rig.discard(first.attachmentID)
            try await rig.discard(first.attachmentID) // 再删一次、不认识的都不出错
            try await rig.discard("不认识")
            #expect(rig.files.contents.count == 1)
            _ = try await rig.upload(chunks: [Data(count: 1)])
        }
    }

    // MARK: - 作废

    @Test("过期、换过令牌的编号用不了,文件删掉")
    func expires() async throws {
        try await withRig { rig in
            let old = try await rig.upload(chunks: [Data([1])])
            rig.clock.advance(by: 7_201)
            let fresh = try await rig.upload(chunks: [Data([2])])
            await rig.expect("failedPrecondition attachment_unavailable") { try await rig.send("", files: [old.attachmentID]) }
            #expect(rig.files.contents.count == 1)
            // 别的配对拿着编号也没用
            await rig.expect("failedPrecondition attachment_unavailable") {
                try RemoteCaller.$pairing.withValue(RemoteCaller.pairing(of: "新令牌")) { _ = try rig.service.claim([fresh.attachmentID]) }
            }
            rig.clock.advance(by: 7_201)
            rig.service.uploads.sweep()
            #expect(rig.files.contents.isEmpty)
        }
    }

    @Test("停掉服务端:在传的、连文件信息都还没发的,都以 stream_cancelled 收尾,清掉半截;传好的留着")
    func shutdown() async throws {
        try await withRig { rig in
            let done = try await rig.upload(chunks: [Data([1])])
            let stuck = [rig.hang(id: "half"), rig.hang(id: nil)]
            #expect(await TestWaits.until { rig.files.contents.count == 2 && rig.service.uploads.open == 2 })
            rig.stop()
            // 停机口是同步的:这一刻就已经叫停。库自己也会报取消,但要晚一会儿,光看收尾的错分不出走的是哪条
            #expect(rig.service.uploads.open == 0)
            for task in stuck {
                await rig.expect("unavailable stream_cancelled") { try await TestWaits.result(task, within: .seconds(20)) }
            }
            #expect(rig.files.contents.count == 1)
            let kept = try RemoteCaller.$pairing.withValue(RemoteCaller.pairing(of: rig.token)) { try rig.service.claim([done.attachmentID]) }
            #expect(kept.map(\.id) == [done.attachmentID])
        }
    }

    // MARK: - 随一句话发出

    @Test("只有附件没有字也能发;重发同一句不会发出两遍;发出后的编号不能再用、也删不掉它")
    func sends() async throws {
        try await withRig { rig in
            let a = try await rig.upload(name: "a.jpg", chunks: [Data([1])]).attachmentID
            let b = try await rig.upload(name: "b.pdf", chunks: [Data([2])]).attachmentID
            try await rig.send("  ", files: [b, a], id: "s1")
            try await rig.send("  ", files: [b, a], id: "s1")
            let delivered = await MainActor.run { (rig.chat.sent, rig.chat.files.map { $0.map(\.name) }) }
            #expect(delivered.0 == [""] && delivered.1 == [["收:b.pdf", "收:a.jpg"]])
            // 同一个编号,附件换了次序或少了一个:不是同一句
            await rig.expect("invalidArgument bad_request") { try await rig.send("  ", files: [a, b], id: "s1") }
            await rig.expect("invalidArgument bad_request") { try await rig.send("  ", files: [], id: "s2") }
            await rig.expect("failedPrecondition attachment_unavailable") { try await rig.send("再发", files: [a], id: "s3") }
            try await rig.discard(a)
            #expect(rig.files.contents.count == 2)
        }
    }

    @Test("有一个编号用不了:整句不发,点出是哪几个,好的留着;补传后用原来的编号再发能成")
    func partlyMissing() async throws {
        try await withRig { rig in
            let good = try await rig.upload(chunks: [Data([1])]).attachmentID
            let missing = await rig.rejection { try await rig.send("看", files: [good, "gone-1", "gone-2"], id: "s1") }
            #expect(missing?.metadata["attachment_ids"] == "gone-1,gone-2")
            #expect(await rig.chat.sent.isEmpty && rig.service.uploads.counts == (0, 1))
            let retried = try await rig.upload(chunks: [Data([2])]).attachmentID
            try await rig.send("看", files: [good, retried], id: "s1")
            #expect(await rig.chat.sent == ["看"])
            await rig.expect("invalidArgument bad_request") { try await rig.send("重复", files: [good, good]) }
            await rig.expect("invalidArgument bad_request") { try await rig.send("太多", files: (0..<11).map { "f\($0)" }) }
        }
    }

    @Test("Mac 上没收成:回错,附件放回去,再发能成")
    func sendFails() async throws {
        try await withRig { rig in
            let file = try await rig.upload(chunks: [Data([1])]).attachmentID
            await MainActor.run { rig.chat.failsToSend = true }
            await rig.expect("internalError internal") { try await rig.send("看", files: [file], id: "s1") }
            await MainActor.run { rig.chat.failsToSend = false }
            try await rig.send("看", files: [file], id: "s1")
            #expect(await rig.chat.sent == ["看"])
        }
    }

    // MARK: - 缩略图

    @Test("缩略图:只给数据源认得的编号;长边缺省 512、最多 2048;同时在取的有上限")
    func thumbnails() async throws {
        var limits = RemoteUploadLimits()
        limits.thumbnails = 0
        try await withRig { rig in
            rig.files.pictures = ["ok": Data([7])]
            for edge: Int32 in [0, 9_999] {
                let jpeg = try await rig.thumbnail("ok", edge: edge)
                #expect(jpeg == Data([7]))
            }
            #expect(rig.files.edges == [512, 2_048])
            for id in ["", "别的", "../../etc/passwd", "no-such"] {
                await rig.expect("notFound thumbnail_unavailable") { try await rig.thumbnail(id, edge: 0) }
            }
        }
        try await withRig(limits: limits) { rig in
            await rig.expect("resourceExhausted too_many_requests") { try await rig.thumbnail("ok", edge: 0) }
        }
        // 只有一个名额:取完、没取到都要还
        limits.thumbnails = 1
        try await withRig(limits: limits) { rig in
            rig.files.pictures = ["ok": Data([7])]
            for _ in 0..<2 {
                try await rig.thumbnail("ok", edge: 0)
                await rig.expect("notFound thumbnail_unavailable") { try await rig.thumbnail("没有", edge: 0) }
            }
        }
    }
}

/// 收下的文件记在内存里
final class FakeAttachments: RemoteAttachmentSource, @unchecked Sendable {
    private final class File: RemoteAttachmentFile {
        let url: URL
        let owner: FakeAttachments

        init(url: URL, owner: FakeAttachments) {
            self.url = url
            self.owner = owner
        }

        func write(_ chunk: Data) { owner.change { $0[url, default: Data()] += chunk } }
        func finish() -> RemoteStoredAttachment {
            owner.beforeFinish?()
            return RemoteStoredAttachment(file: url, name: url.lastPathComponent, isImage: url.pathExtension == "jpg")
        }

        func discard() { owner.change { $0[url] = nil } }
    }

    private let lock = NSLock()
    private var stored: [URL: Data] = [:]
    private var openedCount = 0
    private var thumbnails: [String: Data] = [:]
    private var askedEdges: [Int] = []
    private var finishing: (@Sendable () -> Void)?

    /// 名字 → 内容(名字撞了就只剩一个:测试里各用各的名字)
    var contents: [String: Data] {
        lock.withLock { Dictionary(stored.map { ($0.key.lastPathComponent, $0.value) }, uniquingKeysWith: { first, _ in first }) }
    }

    var opened: Int { lock.withLock { openedCount } }
    var edges: [Int] { lock.withLock { askedEdges } }
    var pictures: [String: Data] {
        get { lock.withLock { thumbnails } }
        set { lock.withLock { thumbnails = newValue } }
    }

    /// 文件写完、还没记上账的那一刻要做的事
    var beforeFinish: (@Sendable () -> Void)? {
        get { lock.withLock { finishing } }
        set { lock.withLock { finishing = newValue } }
    }

    private func change(_ body: (inout [URL: Data]) -> Void) { lock.withLock { body(&stored) } }

    func begin(name: String, mimeType: String) -> any RemoteAttachmentFile {
        lock.withLock {
            openedCount += 1
            let url = URL(fileURLWithPath: "/假的/\(openedCount)/收:\(name)")
            stored[url] = Data()
            return File(url: url, owner: self)
        }
    }

    func remove(_ item: RemoteStoredAttachment) { change { $0[item.file] = nil } }

    func thumbnail(id: String, maxEdge: Int) async -> Data? {
        lock.withLock {
            guard let jpeg = thumbnails[id] else { return nil }
            askedEdges.append(maxEdge)
            return jpeg
        }
    }
}

extension RemoteAttachmentServiceTests {
    /// 一台只绑回环的服务端(附件与对话两个服务)、连着它的客户端
    struct Rig: Sendable {
        let files: FakeAttachments
        let service: RemoteAttachmentService
        let chat: RemoteConversationServiceTests.FakeSource
        let clock: TestClock
        let port: Int
        let client: GRPCClient<HTTP2ClientTransport.Posix>
        var token = "test-token"
        /// 停掉服务端
        var stop: @Sendable () -> Void = {}

        /// 同一台服务端,换一条连接
        func over(_ client: GRPCClient<HTTP2ClientTransport.Posix>) -> Rig {
            Rig(files: files, service: service, chat: chat, clock: clock, port: port, client: client, token: token, stop: stop)
        }

        static func metadata(_ token: String) -> Metadata { ["authorization": .string(token)] }

        private var options: CallOptions {
            var options = CallOptions.defaults
            options.timeout = .seconds(30)
            return options
        }

        @discardableResult
        func upload(id: String = UUID().uuidString, name: String = "x.jpg", size: Int64? = nil, chunks: [Data],
                    token: String? = nil) async throws -> Vela_Remote_V1_UploadReply {
            // 名字各不相同,假件按名字数得清
            let name = name == "x.jpg" ? "\(id.prefix(8)).jpg" : name
            let total = size ?? Int64(chunks.reduce(0) { $0 + $1.count })
            return try await Uploads(wrapping: client).upload(metadata: Self.metadata(token ?? self.token), options: options) { writer in
                try await writer.write(.with { $0.header = .with { $0.clientUploadID = id; $0.name = name; $0.sizeBytes = total } })
                for chunk in chunks { try await writer.write(.with { $0.chunk = chunk }) }
            }
        }

        func uploadWithoutHeader() async throws {
            _ = try await Uploads(wrapping: client).upload(metadata: Self.metadata(token), options: options) { writer in
                try await writer.write(.with { $0.chunk = Data([1]) })
            }
        }

        /// 传了三个字节就挂着(或一直一个字节一个字节地挤),最多 30 秒。没给编号的连文件信息都不发
        func hang(id: String?, size: Int64 = 0, dripping: Bool = false) -> Task<Vela_Remote_V1_UploadReply, any Error> {
            Task {
                try await Uploads(wrapping: client).upload(metadata: Self.metadata(token), options: options) { writer in
                    if let id {
                        try await writer.write(.with { $0.header = .with { $0.clientUploadID = id; $0.name = "\(id).jpg"; $0.sizeBytes = size } })
                        try await writer.write(.with { $0.chunk = Data([1, 2, 3]) })
                    }
                    for _ in 0..<300 {
                        try await Task.sleep(for: .milliseconds(100))
                        if dripping { try await writer.write(.with { $0.chunk = Data([0]) }) }
                    }
                }
            }
        }

        func discard(_ id: String) async throws { try await discard(.attachmentID(id)) }

        func discard(_ target: Vela_Remote_V1_DiscardRequest.OneOf_Target?) async throws {
            _ = try await Uploads(wrapping: client).discard(.with { $0.target = target }, metadata: Self.metadata(token), options: options)
        }

        @discardableResult
        func thumbnail(_ id: String, edge: Int32) async throws -> Data {
            try await Uploads(wrapping: client).thumbnail(.with { $0.thumbnailID = id; $0.maxEdge = edge },
                                                          metadata: Self.metadata(token), options: options).jpeg
        }

        func send(_ text: String, files: [String] = [], id: String = UUID().uuidString) async throws {
            _ = try await Chats(wrapping: client).send(
                .with { $0.text = text; $0.clientRequestID = id; $0.attachmentIds = files },
                metadata: Self.metadata(token), options: options)
        }

        /// 要以「状态码 原因」这种错收场。闭包不写进 `#expect` 里:同一个测试里宏里宏外各有一个同类型的闭包时,
        /// 编译器会认混、跑成另一个(Swift 6.4 实测)
        func expect(_ failure: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> some Any) async {
            let got = await rejection(body).map { "\($0.code) \($0.reason)" }
            #expect(got == failure, sourceLocation: sourceLocation)
        }

        func rejection(_ body: () async throws -> some Any) async -> (code: String, reason: String, metadata: [String: String])? {
            do {
                _ = try await body()
                return nil
            } catch let error as RPCError {
                let info = (try? error.unpackGoogleRPCStatus())?.details.compactMap(\.errorInfo).first
                return (error.code.description, info?.reason ?? error.message, info?.metadata ?? [:])
            } catch {
                return ("\(error)", "", [:])
            }
        }
    }

    func withRig(limits: RemoteUploadLimits = RemoteUploadLimits(), _ body: @Sendable (Rig) async throws -> Void) async throws {
        let files = FakeAttachments()
        let clock = TestClock(Date(timeIntervalSince1970: 1_000_000))
        let service = RemoteAttachmentService(source: files, limits: limits, now: { clock.read })
        let (chat, conversation) = await MainActor.run {
            let chat = RemoteConversationServiceTests.FakeSource(RemoteConversation(rows: [], generation: .init()))
            return (chat, RemoteConversationService(source: chat, attachments: service, now: { clock.read }))
        }
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: [conversation, service],
            auth: AuthServerInterceptor.Config(token: "test-token", admission: OpenAdmission()))
        defer { server.stop() }
        service.pairingChanged(to: RemoteCaller.pairing(of: "test-token")) // 应用里由 RemoteBridge 告诉
        let port = server.port
        try await Self.withClient(port: port) {
            try await body(Rig(files: files, service: service, chat: chat, clock: clock, port: port, client: $0, stop: { server.stop() }))
        }
    }

    static func withClient<Result: Sendable>(
        port: Int, _ body: @Sendable (GRPCClient<HTTP2ClientTransport.Posix>) async throws -> Result
    ) async throws -> Result {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext),
            handleClient: body)
    }
}
