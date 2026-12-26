import Foundation
import GRPCCore
import RemoteBridgeProto
import Testing
import TestWaits
@testable import RemoteBridge

/// 传上来的什么时候不算数(ADR-0036 第 7 节):用户不要了、到期、换令牌、关监听
extension RemoteAttachmentServiceTests {
    private static let superseded = "aborted upload_superseded"

    // MARK: - 按手机自己的编号删

    @Test("按上传编号删:在传的叫停,传好没发的删掉,都不留文件、不占名额;同一个编号还能从头再传")
    func discardsByClientID() async throws {
        try await withRig { rig in
            let running = rig.hang(id: "a")
            #expect(await TestWaits.until { rig.files.contents.values.first?.count == 3 })
            try await rig.discard(.clientUploadID("a"))
            await rig.expect(Self.superseded) { try await TestWaits.result(running, within: .seconds(20)) }
            #expect(rig.files.contents.isEmpty && rig.service.uploads.counts == (0, 0))

            _ = try await rig.upload(id: "b", chunks: [Data([1])])
            try await rig.discard(.clientUploadID("b"))
            #expect(rig.files.contents.isEmpty && rig.service.uploads.counts == (0, 0))
            _ = try await rig.upload(id: "b", chunks: [Data([1, 2])])
            #expect(rig.files.contents.values.map(\.count) == [2])
        }
    }

    @Test("删的那一刻刚好存完、还没记上账:照样删掉,那次上传说得出原因")
    func discardWhileFinishing() async throws {
        try await withRig { rig in
            let (uploads, pairing) = (rig.service.uploads, RemoteCaller.pairing(of: rig.token))
            rig.files.beforeFinish = {
                uploads.discard(.client("a"), pairing: pairing, stopping: remoteRejection(.uploadSuperseded, detail: "不要了"))
            }
            await rig.expect(Self.superseded) { try await rig.upload(id: "a", chunks: [Data([1])]) }
            #expect(rig.files.contents.isEmpty && uploads.counts == (0, 0))
        }
    }

    @Test("按上传编号删:已随话发出的、不认识的、别的配对的都不动;两种编号都没给的拒")
    func discardLeavesOthersAlone() async throws {
        try await withRig { rig in
            let sent = try await rig.upload(id: "sent", chunks: [Data([1])])
            try await rig.send("看", files: [sent.attachmentID])
            try await rig.discard(.clientUploadID("sent"))
            _ = try await rig.upload(id: "kept", chunks: [Data([2])])
            let running = rig.hang(id: "going")
            defer { running.cancel() }
            #expect(await TestWaits.until { rig.files.contents.count == 3 })
            try await rig.discard(.clientUploadID("不认识"))
            for id in ["kept", "going"] {
                rig.service.uploads.discard(.client(id), pairing: "别的配对", stopping: remoteRejection(.uploadSuperseded, detail: ""))
            }
            #expect(rig.files.contents.count == 3 && rig.service.uploads.counts == (1, 1))
            await rig.expect("invalidArgument bad_request") { try await rig.discard(nil) }
        }
    }

    // MARK: - 到期

    @Test("到期了自己会删:没有新的调用进来也一样")
    func sweepsByItself() async throws {
        var limits = RemoteUploadLimits()
        limits.retention = 0
        try await withRig(limits: limits) { rig in
            _ = try await rig.upload(chunks: [Data([1])])
            #expect(await TestWaits.until(within: .seconds(10)) { rig.files.contents.isEmpty && rig.service.uploads.counts.held == 0 })
        }
    }

    // MARK: - 换令牌、关监听

    @Test("换了令牌:旧配对在传的(连没发文件信息的)叫停、传好的删掉;晚到的旧调用进不来,也清不掉新配对的")
    @MainActor
    func rotatingTheToken() async throws {
        let folder = try TestSupport.makeTempDir()
        defer { TestSupport.cleanup(folder) }
        let tokenURL = folder.appendingPathComponent("token")
        let files = FakeAttachments()
        let service = RemoteAttachmentService(source: files)
        let chat = RemoteConversationServiceTests.FakeSource(RemoteConversation(rows: [], generation: .init()))
        let bridge = RemoteBridge(
            version: AppVersion(version: "1", build: "1"), tokenURL: tokenURL, port: 0, host: "127.0.0.1", deviceName: "测试的 Mac",
            probe: { Facts.empty() }, extraServices: { [service] })
        await bridge.setListening(true)
        let old = try readTokenFile(at: tokenURL)
        let port = try #require(bridge.status.listeners.first?.port)

        try await Self.withClient(port: port) { client in
            let rig = Rig(files: files, service: service, chat: chat, clock: TestClock(Date()), port: port, client: client, token: old)
            _ = try await rig.upload(chunks: [Data([1])])
            let stuck = [rig.hang(id: "half"), rig.hang(id: nil)]
            #expect(await TestWaits.until { files.contents.count == 2 && service.uploads.open == 2 })
            try await bridge.rotateToken()
            for task in stuck {
                await rig.expect("unavailable stream_cancelled") { try await TestWaits.result(task, within: .seconds(20)) }
            }
            #expect(files.contents.isEmpty && service.uploads.counts == (0, 0))
        }

        let new = try readTokenFile(at: tokenURL)
        let newPort = try #require(bridge.status.listeners.first?.port)
        try await Self.withClient(port: newPort) { client in
            let rig = Rig(files: files, service: service, chat: chat, clock: TestClock(Date()), port: newPort, client: client, token: new)
            let fresh = try await rig.upload(chunks: [Data([2])])
            await rig.expect("unauthenticated unauthorized") { try service.uploads.enter(pairing: RemoteCaller.pairing(of: old)) { _ in } }
            #expect(files.contents.count == 1)

            // 关掉监听:新来的不收,传好的留着;重新打开还是这份配对,照样能发
            await bridge.setListening(false)
            let pairing = RemoteCaller.pairing(of: new)
            await rig.expect("unavailable stream_cancelled") { try service.uploads.enter(pairing: pairing) { _ in } }
            await bridge.setListening(true)
            let kept = try RemoteCaller.$pairing.withValue(pairing) { try service.claim([fresh.attachmentID]) }
            #expect(kept.count == 1 && files.contents.count == 1)
        }
        await bridge.setListening(false)
    }

    @Test("换令牌之后才放回来的旧附件(话没发成):下一次上传开始时清掉")
    func dropsWhatCameBackLate() async throws {
        try await withRig { rig in
            let late = try await rig.upload(name: "旧.jpg", chunks: [Data([1])])
            let claimed = try RemoteCaller.$pairing.withValue(RemoteCaller.pairing(of: rig.token)) { try rig.service.claim([late.attachmentID]) }
            rig.service.pairingChanged(to: "另一份")
            rig.service.uploads.putBack(claimed)
            #expect(rig.service.uploads.counts.held == 1)
            let ticket = try rig.service.uploads.enter(pairing: "另一份") { _ in }
            let finished = try rig.service.uploads.begin(ticket, .init(clientID: "新", name: "新.jpg", size: 1))
            #expect(finished == nil && rig.service.uploads.counts == (1, 0) && rig.files.contents.isEmpty)
        }
    }
}
