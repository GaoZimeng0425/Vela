import Foundation
import Testing
@testable import AgentCore

/// 记忆目录进请求尾部(ADR-0024 4.9 第 10 条、4.8 第 9 条):每步现画、接在状态块之后;原文记进请求配置,
/// 目录变了才重记一条;按账复原时拼回尾部,与当时发出的逐字相同。
@Suite("循环:记忆目录进请求尾部")
struct MemoryCatalogTailTests {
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

    private func requestConfigs(_ log: Conversation) -> [RequestConfig] {
        log.entries.compactMap { if case .request(let config) = $0.kind { config } else { nil } }
    }

    @Test("目录接在状态块之后出请求;请求戳只记状态块,目录记在引用的请求配置里;按账复原逐字相同")
    func catalogInTailAndRestorable() async throws {
        let model = CapturingModel()
        let catalog = "<vela:memory>\nn-000001 2026-12-12 笔记:周五要交周报\n</vela:memory>"
        let outcome = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                          context: ScriptedTail(["<vela:tasks>\nt-1\n</vela:tasks>"]),
                                          memoryCatalog: ScriptedTail([catalog]))
            .run(Conversation(items: [.user("用户说:「上次说的周报呢」")]))
        #expect(model.requests.count == 2)
        #expect(model.requests.allSatisfy { $0.runtimeContext == "<vela:tasks>\nt-1\n</vela:tasks>\n" + catalog })
        let log = outcome.conversation
        #expect(requestConfigs(log).map(\.memoryCatalog) == [catalog])  // 没变:只记一条
        let replies = log.entries.filter { $0.requestStamp != nil }
        #expect(replies.map { $0.requestStamp?.runtimeContext } == ["<vela:tasks>\nt-1\n</vela:tasks>", "<vela:tasks>\nt-1\n</vela:tasks>"])
        #expect(try replies.map { try log.restoredRequest(forReplySeq: $0.seq) } == model.requests)
        // 目录不进历史
        #expect(!log.items.contains { if case .user(let t) = $0 { t.contains("vela:memory") } else { false } })
    }

    @Test("目录变了:重记一条请求配置,之后的回复指向新的那条;两次请求都复原得出")
    func catalogChangeRecordsNewRequest() async throws {
        let model = CapturingModel()
        let outcome = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                          memoryCatalog: ScriptedTail(["目录一版", "目录二版"]))
            .run(Conversation(items: [.user("用户说:「你好」")]))
        let log = outcome.conversation
        #expect(requestConfigs(log).map(\.memoryCatalog) == ["目录一版", "目录二版"])
        #expect(model.requests.map(\.runtimeContext) == ["目录一版", "目录二版"])
        let replies = log.entries.filter { $0.requestStamp != nil }
        #expect(Set(replies.compactMap { $0.requestStamp?.requestSeq }).count == 2)
        #expect(try replies.map { try log.restoredRequest(forReplySeq: $0.seq) } == model.requests)
    }

    @Test("目录现画为空:配置里不带、尾部只剩状态块;两样都空不带尾部")
    func emptyCatalog() async throws {
        let model = CapturingModel()
        let outcome = try await AgentLoop(model: model, tools: OkTools(), sensors: nil, system: "s",
                                          context: ScriptedTail(["状态"]), memoryCatalog: ScriptedTail([""]))
            .run(Conversation(items: [.user("用户说:「你好」")]))
        #expect(model.requests.allSatisfy { $0.runtimeContext == "状态" })
        #expect(requestConfigs(outcome.conversation).allSatisfy { $0.memoryCatalog == nil })

        let bare = CapturingModel()
        _ = try await AgentLoop(model: bare, tools: OkTools(), sensors: nil, system: "s", memoryCatalog: ScriptedTail([""]))
            .run(Conversation(items: [.user("用户说:「你好」")]))
        #expect(bare.requests.allSatisfy { $0.runtimeContext == nil })
    }

    @Test("记账按整条尾部算:压缩口拿到的外壳带着目录")
    func envelopeCarriesCatalog() async throws {
        let spy = RuntimeContextLoopTests.EnvelopeSpy()
        _ = try await AgentLoop(model: CapturingModel(), tools: OkTools(), sensors: nil, system: "s",
                                context: ScriptedTail(["状态"]), compactor: spy, memoryCatalog: ScriptedTail(["目录"]))
            .run(Conversation(items: [.user("用户说:「你好」")]))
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
}
