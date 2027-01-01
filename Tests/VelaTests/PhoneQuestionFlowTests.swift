import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridgeProto
import Session
import Testing
import TestWaits
@testable import RemoteBridge
@testable import Vela

/// 手机答提问整条路(ADR-0070):真问人中心 + 真服务端 + 真客户端,只绑回环、端口内核分配
@Suite(.timeLimit(.minutes(5)))
@MainActor
struct PhoneQuestionFlowTests {
    private typealias Client = Vela_Remote_V1_QuestionService.Client<HTTP2ClientTransport.Posix>

    private final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [Vela_Remote_V1_QuestionEvent] = []
        func append(_ event: Vela_Remote_V1_QuestionEvent) { lock.withLock { events.append(event) } }
        var all: [Vela_Remote_V1_QuestionEvent] { lock.withLock { events } }
    }

    private nonisolated static let metadata: Metadata = ["authorization": "test-token"]

    /// 答一次;被拒时返回 ErrorInfo 之前的那个前缀
    private nonisolated static func answer(
        _ client: Client, _ id: String, _ reply: Vela_Remote_V1_AnswerQuestionRequest.OneOf_Reply
    ) async throws -> String {
        do {
            _ = try await client.answer(.with {
                $0.requestID = id
                $0.reply = reply
            }, metadata: metadata)
            return "ok"
        } catch let error as RPCError {
            return String(error.message.prefix { $0 != ":" })
        }
    }

    @Test("连上先给在等的那张;不合法的回答不动卡;手机答了模型拿到、晚到的不生效;下一张被停掉也撤卡")
    func answeredFromPhone() async throws {
        let questions = QuestionCenter()
        let wired = PhoneQuestionSource.wired(questions: questions)
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: wired.services(),
            auth: AuthServerInterceptor.Config(token: "test-token", admission: RemoteNetwork.loopback.admission))
        defer { server.stop() }

        let asking = QuestionCenter.Asking(question: "发给哪个张伟?", options: [.init(label: "设计", description: "常联系"), .init(label: "财务")],
                                           recommended: 0)
        let first = Task { @MainActor in try await questions.ask(asking) }
        #expect(await TestWaits.untilOnMain { questions.pending != nil })
        let id = try #require(questions.pending?.requestID)

        let box = EventBox()
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: server.port), transportSecurity: .plaintext)
        ) { grpc in
            let client = Client(wrapping: grpc)
            let watching = Task {
                try await client.watch(.init(), metadata: Self.metadata) { response in
                    for try await event in response.messages { box.append(event) }
                }
            }
            defer { watching.cancel() }
            #expect(await TestWaits.untilOnMain { box.all.count == 1 })
            let shown = box.all.first?.snapshot.pending
            #expect(shown?.requestID == id && shown?.options.map(\.label) == ["设计", "财务"] && shown?.recommended == 0)

            let outOfRange = try await Self.answer(client, id, .selection(.with { $0.selected = [5] }))
            let tooMany = try await Self.answer(client, id, .selection(.with { $0.selected = [0, 1] }))
            let blank = try await Self.answer(client, id, .selection(.with { $0.custom = "  " }))
            #expect([outOfRange, tooMany, blank] == ["bad_request", "bad_request", "bad_request"])
            let stillPending = await questions.pending?.requestID
            #expect(stillPending == id)
            let accepted = try await Self.answer(client, id, .selection(.with { $0.selected = [1] }))
            let heard = try await first.value
            #expect(accepted == "ok" && heard == .selected([1], custom: nil))
            let late = try await Self.answer(client, id, .skip(.init()))
            #expect(late == "question_resolved")
            #expect(await TestWaits.untilOnMain { box.all.last?.resolved.text == "已在手机上回答" })

            let second = Task { @MainActor in try await questions.ask(asking) }
            #expect(await TestWaits.untilOnMain { box.all.last?.pending.question == "发给哪个张伟?" })
            second.cancel()
            #expect(await TestWaits.untilOnMain { box.all.last?.resolved.text == "这一轮停了,不用答了" })
            #expect(box.all.count == 4)
        }
    }
}
