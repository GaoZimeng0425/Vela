import AgentCore
import EventCore
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import RemoteBridge
import RemoteBridgeProto
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 手机传一个文件、随一句话发出,整条走通(ADR-0036 第 7 节):真服务端与真客户端(只绑回环)、组装根同一份装配、真的打字入口与事件日志
@MainActor
@Suite("手机带附件发话", .timeLimit(.minutes(5)))
struct PhoneAttachmentFlowTests {
    @Test("传图与文件、只发附件不打字:事件里带着附件库里的路径与手机来路;文件原样、带隔离标记;没发出的那处空了")
    func uploadThenSend() async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let store = EventStore.inMemory()
        let entries = InputEntries(hub: EventHub(store: store, routes: BuiltinRoutes.table))
        entries.open()
        let wired = PhoneConversationSource.wired(
            feed: ChatFeed(), clocks: TurnClockMonitor(), permissions: PermissionState(),
            incoming: sandbox.incoming, store: sandbox.store,
            send: { entries.sendTyped($0, via: InputEntries.phoneVia, attachments: $1, store: sandbox.store) }, stop: {})
        let tokenURL = sandbox.base.appendingPathComponent("token")
        let bridge = RemoteBridge(version: .runningApp, tokens: FileTokenStore(url: tokenURL), port: 0, host: "127.0.0.1", deviceName: "测试的 Mac",
                                  probe: { ListenFacts(tailscaleIPs: nil, local: [], defaultInterface: nil) }, extraServices: wired.services)
        await bridge.setListening(true)
        let port = try #require(bridge.status.listeners.first?.port)
        let metadata: Metadata = try ["authorization": .string(String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))]

        let picture = try AttachmentSandbox.image()
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            let photo = try await Self.upload("../IMG 1.png", picture, over: client, metadata)
            let sheet = try await Self.upload("表.csv", Data("1,2".utf8), over: client, metadata)
            #expect(photo.name == "IMG 1.png" && photo.kind == .image && sheet.kind == .file)
            _ = try await Vela_Remote_V1_ConversationService.Client(wrapping: client).send(
                .with { $0.clientRequestID = "s1"; $0.attachmentIds = [photo.attachmentID, sheet.attachmentID] },
                metadata: metadata, options: RemoteFixtureRecording.options)
        }
        await bridge.setListening(false)

        #expect(await TestWaits.untilOnMain { (try? store.events(ofType: "input.typed").events.count) == 1 })
        let event = try #require(store.events(ofType: "input.typed").events.first)
        #expect(MainAgentPort.fields(event.body)["via"] == InputEntries.phoneVia && MainAgentPort.fields(event.body)["text"] == "")
        let files = MainAgentPort.attachments(in: event.body)
        #expect(files.map(\.name) == ["IMG 1.png", "表.csv"] && files.map(\.kind) == [.image, .file])
        let landed = files.map { URL(fileURLWithPath: $0.path) }
        #expect(landed.allSatisfy { AttachmentStore.isInside($0, sandbox.root) && PhoneUploadFile.isQuarantined($0) })
        #expect(try landed.map { try Data(contentsOf: $0) } == [picture, Data("1,2".utf8)])
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.incoming.root.path).isEmpty)
    }

    private nonisolated static func upload(
        _ name: String, _ data: Data, over client: GRPCClient<HTTP2ClientTransport.Posix>, _ metadata: Metadata
    ) async throws -> Vela_Remote_V1_UploadReply {
        try await Vela_Remote_V1_AttachmentService.Client(wrapping: client).upload(
            metadata: metadata, options: RemoteFixtureRecording.options
        ) { writer in
            try await writer.write(.with {
                $0.header = .with { $0.clientUploadID = UUID().uuidString; $0.name = name; $0.sizeBytes = Int64(data.count) }
            })
            for start in stride(from: 0, to: data.count, by: 64) {
                try await writer.write(.with { $0.chunk = data.subdata(in: start..<min(start + 64, data.count)) })
            }
        }
    }
}
