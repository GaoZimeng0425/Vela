import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import RemoteBridge
import RemoteBridgeProto
import Testing
import TestWaits
@testable import Vela

/// 推送流的跨端对账夹具(ADR-0061,做法照 `ApprovalFlowFixtureTests`):Mac 端用真的数据源、真的服务端与
/// 真的客户端(只绑回环),把推送流会下发的全部内容(首条整份、新推的、第二条流中途打开、停机收尾)存成
/// `proto/vela/remote/v1/testdata/pushes.json`;Android 端的测试读同一份,喂给它的 `PushWatch`、与每一步的
/// `after` 比对。时钟与编号都写死,录出来逐字节稳定。带 `VELA_WRITE_PUSH_FIXTURE=1` 时重写文件。
@MainActor
@Suite("PushFlowFixture", .timeLimit(.minutes(5)))
struct PushFlowFixtureTests {
    private typealias Client = Vela_Remote_V1_PushService.Client<HTTP2ClientTransport.Posix>
    private typealias StreamEnd = RemoteFixtureRecording.StreamEnd
    private typealias EventBox = RemoteFixtureRecording.EventBox<Vela_Remote_V1_PushEvent>

    private static let fixturePath = "proto/vela/remote/v1/testdata/pushes.json"
    private nonisolated static let token = "test-token"
    /// 固定的「现在」:时钟不拨,录出来逐字节稳定
    private nonisolated static let now = Date(timeIntervalSince1970: 1_000_000)

    @Test("推送流的夹具:重跑场景,与 proto/vela/remote/v1/testdata/pushes.json 逐步一致")
    func recordedFlowMatchesTheFixture() async throws {
        let source = PhonePushSource(now: { Self.now })
        let service = RemotePushService(source: source, now: { Self.now })
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: [service],
            auth: AuthServerInterceptor.Config(token: Self.token, admission: RemoteNetwork.loopback.admission))
        defer { server.stop() }
        let run = Run(source: source, server: server)
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: server.port), transportSecurity: .plaintext)
        ) { client in
            try await run.play(Client(wrapping: client))
        }
        try RemoteFixtureRecording.writeOrCompare(
            ["scenario": "phone-pushes", "steps": try Self.tree(from: run.steps)],
            fixturePath: Self.fixturePath, envKey: "VELA_WRITE_PUSH_FIXTURE")
    }

    /// 一步的记录
    private struct Step {
        var note: String
        var open = false
        var open2 = false
        var events: [Vela_Remote_V1_PushEvent] = []
        var events2: [Vela_Remote_V1_PushEvent] = []
        var streamEnded: StreamEnd?
        var streamEnded2: StreamEnd?
        /// 这一步之后,后台里的手机记得的编号(都弹过)
        var seen: [String] = []
    }

    /// 场景的进行:每一步做一件事、等两条流都收到这一步的事件,记下
    @MainActor
    private final class Run {
        let source: PhonePushSource
        let server: RemoteServer
        let box = EventBox()
        let box2 = EventBox()
        private(set) var steps: [Step] = []
        /// 两条流各已记到第几条
        private var taken = 0
        private var taken2 = 0
        private var seen: [String] = []
        private var first: Task<StreamEnd?, Error>?
        private var second: Task<StreamEnd?, Error>?

        init(source: PhonePushSource, server: RemoteServer) {
            self.source = source
            self.server = server
        }

        func play(_ client: Client) async throws {
            first = Self.watch(client, into: box)
            try await step("开流:首条是整份,Mac 上最近没有推过,是空的", until: { self.box.count >= 1 }) { $0.open = true }

            try await step("定时的事做完了:推一条,标题与正文 Mac 写好", until: { self.box.count >= 2 }) { _ in
                self.source.post(PushFlowFixtureTests.push("p1"))
                self.seen.append("p1")
            }

            second = Self.watch(client, into: box2)
            try await step("第二条流中途打开:首条整份带着之前推过的", until: { self.box2.count >= 1 }) { $0.open2 = true }

            try await step("又推一条(没做成的那种):两条流各收各的", until: { self.box.count >= 3 && self.box2.count >= 2 }) { _ in
                self.source.post(PushFlowFixtureTests.push("p2"))
                self.seen.append("p2")
            }

            server.stop()
            var end = Step(note: "服务端停机:两条流各以 UNAVAILABLE(stream_cancelled) 收尾")
            end.seen = seen
            end.streamEnded = try await first?.value
            end.streamEnded2 = try await second?.value
            steps.append(end)
        }

        /// 开一条流读到收尾为止(停机那一步取它的收尾状态)
        private nonisolated static func watch(_ client: Client, into box: EventBox) -> Task<StreamEnd?, Error> {
            Task {
                do {
                    try await client.watch(
                        request: GRPCCore.ClientRequest(
                            message: Vela_Remote_V1_WatchPushesRequest(),
                            metadata: RemoteFixtureRecording.metadata(PushFlowFixtureTests.token)),
                        options: RemoteFixtureRecording.options
                    ) { response in
                        for try await event in response.messages { box.append(event) }
                    }
                    return nil
                } catch let error as RPCError {
                    return RemoteFixtureRecording.end(of: error)
                }
            }
        }

        /// 做一件事、等到两条流都收到了,把新到的记成一步
        private func step(_ note: String, until ready: @MainActor () -> Bool, _ action: (inout Step) -> Void) async throws {
            var step = Step(note: note)
            action(&step)
            #expect(await TestWaits.untilOnMain(ready))
            step.events = Array(box.events.dropFirst(taken))
            step.events2 = Array(box2.events.dropFirst(taken2))
            taken = box.count
            taken2 = box2.count
            step.seen = seen
            steps.append(step)
        }
    }

    private static func push(_ id: String) -> Vela_Remote_V1_Push {
        .with {
            $0.pushID = id
            $0.kind = id == "p2" ? .scheduleFailed : .scheduleDone
            $0.title = id == "p2" ? "定时「周报」没做成" : "定时「早报」做完了"
            $0.body = id == "p2" ? "大脑出错:模型没答" : "今天三件事"
            $0.finishedAtMs = 1_000_000_000
            $0.turnRowID = id == "p2" ? 30 : 12
        }
    }

    private static func tree(from steps: [Step]) throws -> [[String: Any]] {
        try steps.map { step in
            var tree: [String: Any] = [
                "note": step.note,
                "after": ["seen": step.seen],
                "events": try step.events.map { try RemoteFixtureRecording.object($0) },
                "events_b64": try step.events.map { try RemoteFixtureRecording.base64($0) },
                "events_2": try step.events2.map { try RemoteFixtureRecording.object($0) },
                "events_2_b64": try step.events2.map { try RemoteFixtureRecording.base64($0) },
            ]
            if step.open { tree["open"] = [String: Any]() }
            if step.open2 { tree["open_2"] = [String: Any]() }
            if let end = step.streamEnded { tree["stream_ended"] = ["code": end.code, "reason": end.reason] }
            if let end = step.streamEnded2 { tree["stream_ended_2"] = ["code": end.code, "reason": end.reason] }
            return tree
        }
    }
}
