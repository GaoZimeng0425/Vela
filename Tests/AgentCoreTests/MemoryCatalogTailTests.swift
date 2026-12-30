import Foundation
import SessionCore
import Testing
@testable import AgentCore

/// 记忆目录进请求尾部(ADR-0024 4.9 第 10 条、4.8 第 9 条):每步现画、接在状态块之后;原文记进每条请求的尾部记录,
/// 按日志复原时拼回尾部,与当时发出的逐字相同。
@Suite("循环:记忆目录进请求尾部", .timeLimit(.minutes(5)))
struct MemoryCatalogTailTests {
    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    typealias CapturingModel = RuntimeContextLoopTests.CapturingModel
    typealias OkTools = RuntimeContextLoopTests.OkTools

    /// 按调用次数依次给出的现画结果(用完重复最后一个)
    final class ScriptedTail: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var renders: [String]
        init(_ renders: [String]) { self.renders = renders }
        func render() async -> String {
            lock.withLock { renders.count > 1 ? renders.removeFirst() : renders[0] }
        }
    }

    /// 数现画了几次;每次给出带次数的目录
    final class CountingCatalog: RuntimeContextProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func render() async -> String {
            let i = lock.withLock { () -> Int in
                n += 1
                return n
            }
            return "<vela:memory>\n第 \(i) 版\n</vela:memory>"
        }

        var renders: Int { lock.withLock { n } }
    }

    /// 第一次请求报上下文超长,之后回「好」;记下每次完整请求
    final class OverflowOnceModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [ModelRequest] = []
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let first = lock.withLock { () -> Bool in
                seen.append(request)
                return seen.count == 1
            }
            return AsyncThrowingStream {
                if first { $0.finish(throwing: ContextWindowExceeded(detail: "超长")); return }
                $0.yield(.done(AssistantMessage(text: "好")))
                $0.finish()
            }
        }

        var requests: [ModelRequest] { lock.withLock { seen } }
    }

    private static let hello = [OpeningInput(id: nil, text: "用户说:「你好」")]

    @Test("目录接在状态块之后出请求;每条请求的尾部记录分记状态块与目录;按日志复原逐字相同")
    func catalogInTailAndRestorable() async throws {
        let model = CapturingModel()
        let catalog = "<vela:memory>\nn-000001 2026-12-12 笔记:周五要交周报\n</vela:memory>"
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(ScriptedTail(["<vela:tasks>\nt-1\n</vela:tasks>"]),
                                                          catalog: ScriptedTail([catalog])))
            .run(session, opening: [OpeningInput(id: nil, text: "用户说:「上次说的周报呢」")])
        #expect(model.requests.count == 2)
        #expect(model.requests.allSatisfy { $0.runtimeContext == "<vela:tasks>\nt-1\n</vela:tasks>\n" + catalog })
        let tails = requestTails(session)
        #expect(tails.map(\.catalog) == [catalog, catalog])
        #expect(tails.map(\.perStep) == ["<vela:tasks>\nt-1\n</vela:tasks>", "<vela:tasks>\nt-1\n</vela:tasks>"])
        #expect(try restoredRequests(session) == model.requests)
        // 目录不进给模型的历史
        #expect(!session.modelItems.contains { if case .user(let t) = $0 { t.contains("vela:memory") } else { false } })
    }

    @Test("目录变了:每条请求各记一份尾部原文;两次请求都复原得出")
    func catalogChangeRecordsNewRequest() async throws {
        let model = CapturingModel()
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(nil, catalog: ScriptedTail(["目录一版", "目录二版"])))
            .run(session, opening: Self.hello)
        #expect(requestTails(session).map(\.catalog) == ["目录一版", "目录二版"])
        #expect(model.requests.map(\.runtimeContext) == ["目录一版", "目录二版"])
        #expect(try restoredRequests(session) == model.requests)
    }

    @Test("目录现画为空:配置里不带、尾部只剩状态块;两样都空不带尾部")
    func emptyCatalog() async throws {
        let model = CapturingModel()
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(ScriptedTail(["状态"]), catalog: ScriptedTail([""])))
            .run(session, opening: Self.hello)
        #expect(model.requests.allSatisfy { $0.runtimeContext == "状态" })
        #expect(requestTails(session).allSatisfy { $0.catalog == nil })

        let bare = CapturingModel()
        _ = try await AgentLoop(model: bare, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(nil, catalog: ScriptedTail([""])))
            .run(try makeSession(), opening: Self.hello)
        #expect(bare.requests.allSatisfy { $0.runtimeContext == nil })
    }

    @Test("记账按整条尾部算:压缩口拿到的外壳带着目录")
    func envelopeCarriesCatalog() async throws {
        let spy = RuntimeContextLoopTests.EnvelopeSpy()
        _ = try await AgentLoop(model: CapturingModel(), tools: OkTools(), sensors: nil, system: "s",
                                compactor: spy, events: LoopEvents().tail(ScriptedTail(["状态"]), catalog: ScriptedTail(["目录"])))
            .run(try makeSession(), opening: Self.hello)
        #expect(!spy.envelopes.isEmpty)
        #expect(spy.envelopes.allSatisfy { $0.runtimeContext == "状态\n目录" })
    }

    @Test("请求配置落盘:没带目录时不写这个字段(与早先的记录同样子),早先的记录照常读回;带目录的往返不变")
    func requestConfigCoding() throws {
        let plain = RequestConfig(system: "sys", tools: [], model: "glm")
        let json = try #require(String(data: JSONEncoder().encode(plain), encoding: .utf8))
        #expect(!json.contains("memoryCatalog"))
        let legacy = Data(#"{"system":"sys","tools":[],"model":"glm"}"#.utf8)
        #expect(try JSONDecoder().decode(RequestConfig.self, from: legacy) == plain)
        let withCatalog = RequestConfig(system: "sys", tools: [], model: "glm", memoryCatalog: "目录")
        #expect(try JSONDecoder().decode(RequestConfig.self, from: JSONEncoder().encode(withCatalog)) == withCatalog)
    }

    @Test("每步只现画一次目录:现画次数 = 步数 = 请求次数")
    func rendersOncePerStep() async throws {
        let model = CapturingModel()
        let catalog = CountingCatalog()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                events: LoopEvents().tail(nil, catalog: catalog))
            .run(try makeSession(), opening: Self.hello)
        #expect(model.requests.count == 2)
        #expect(catalog.renders == 2)
    }

    @Test("超长强制压缩后重发:重发带的是这一步同一份目录(不再现画),回复按账复原与重发的那次逐字相同")
    func overflowResendCarriesCatalog() async throws {
        let model = OverflowOnceModel()
        let catalog = CountingCatalog()
        let session = try makeSession()
        _ = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                compactor: ContextOverflowLoopTests.RecordingCompactor(),
                                events: LoopEvents().tail(ScriptedTail(["状态"]), catalog: catalog))
            .run(session, opening: [OpeningInput(id: nil, text: "很长的一段")])
        #expect(model.requests.count == 2)
        #expect(catalog.renders == 1)
        let expectedTail = "状态\n<vela:memory>\n第 1 版\n</vela:memory>"
        #expect(model.requests.allSatisfy { $0.runtimeContext == expectedTail })
        #expect(model.requests[1].items.first == .user("〔短〕"))
        // 重发那次另记一条尾部原文;有回复的只有它
        #expect(requestTails(session).count == 2)
        #expect(try restoredRequests(session) == [model.requests[1]])
    }
}
