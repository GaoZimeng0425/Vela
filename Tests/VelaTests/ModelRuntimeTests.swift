import AgentCore
import Foundation
import Provider
import SessionCore
import Testing
@testable import Vela

@Suite("保存即生效")
struct ModelRuntimeTests {
    private let request = ModelRequest(system: "s", items: [.user("hi")])

    private final class Watched: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        var all: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }

    private struct Tagged: LanguageModel {
        let inner: any LanguageModel
        let seen: Watched
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            seen.add("wrapped")
            return inner.stream(request)
        }
    }

    private struct FixedTools: ToolExecuting {
        var specs: [ToolSpec] { ["click", "look", "read_image"].map { ToolSpec(name: $0, description: "", parameters: []) } }
        func execute(_ call: ToolCall) async throws -> ToolResult { .success(call.name) }
    }

    private func runtime(_ config: ModelConfig, _ wire: Wire, _ watched: Watched = Watched(),
                         _ wrapped: Watched = Watched(), keys: ModelKeyResolver? = nil) throws -> ModelRuntime {
        ModelRuntime(config: config, keys: try keys ?? Fixtures.resolver(), transport: wire.transport,
                     watch: { watched.add($0) }, wrapping: { Tagged(inner: $0, seen: wrapped) })
    }

    @Test("换配置后下一次请求用新的;拿在手里的转发对象不用换;每个客户端都套着")
    func switches() async throws {
        let wire = Wire(), wrapped = Watched()
        let runtime = try runtime(Fixtures.config(), wire, Watched(), wrapped)
        let brain = runtime.brain
        _ = try await brain.complete(request)
        #expect(wire.drain().map(\.model) == ["flash"])
        #expect(runtime.decisionModelName == "flash" && runtime.contextWindow == 1_000_000)

        runtime.apply(Fixtures.config(decision: "text"))
        _ = try await brain.complete(request)
        #expect(wire.drain().map(\.model) == ["text"])
        #expect(runtime.decisionModelName == "text" && runtime.contextWindow == 200_000)
        #expect(wrapped.all.count == 2)
    }

    @Test("在途的请求用旧的跑完")
    func inFlight() async throws {
        let wire = Wire()
        let runtime = try runtime(Fixtures.config(), wire)
        let stream = runtime.brain.stream(request)
        runtime.apply(Fixtures.config(decision: "text"))
        for try await _ in stream {}
        #expect(wire.drain().map(\.model) == ["flash"])
    }

    @Test("换 key 时新 key 也盯上")
    func watchesNewKeys() throws {
        let watched = Watched(), keychain = MemoryKeychain()
        let keys = try Fixtures.resolver(keychain)
        let runtime = try runtime(Fixtures.config(), Wire(), watched, keys: keys)
        #expect(Set(watched.all) == ["sk-z", "sk-o"])
        try keys.keys.save("sk-new-key", for: .default)
        runtime.apply(Fixtures.config())
        #expect(watched.all.contains("sk-new-key"))
    }

    @Test("没有能看图的模型时 look / read_image 从目录里消失,有了就出现")
    func visionTools() async throws {
        let runtime = try runtime(Fixtures.config(vision: .off), Wire())
        let tools = VisionGatedTools(inner: FixedTools()) { runtime.hasVision }
        #expect(tools.specs.map(\.name) == ["click"])
        #expect(try await tools.execute(ToolCall(name: "look", args: [:])).ok == false)
        runtime.apply(Fixtures.config())
        #expect(tools.specs.map(\.name) == ["click", "look", "read_image"])
        #expect(try await tools.execute(ToolCall(name: "look", args: [:])).ok)
    }

    @Test("两类 Agent 的压缩器:窗口与模型名跟着当前配置,只有干活 Agent 留开场")
    func compactorFactory() throws {
        let runtime = try runtime(Fixtures.config(), Wire())
        let compactors = [runtime.compactor(for: .main), runtime.compactor(for: .worker)]
        func built() throws -> [SummaryCompaction] {
            try compactors.map { try #require($0.make() as? SummaryCompaction) }
        }
        #expect(try built().map(\.openingKept) == [0, 1])
        #expect(try built().map(\.slimming.budget.windowTokens) == [1_000_000, 1_000_000])
        runtime.apply(Fixtures.config(decision: "text"))
        #expect(try built().map(\.slimming.budget.windowTokens) == [200_000, 200_000])
        #expect(try built().map(\.modelName) == ["text", "text"])
    }

    @Test("压缩器每次按当时的配置现建")
    func liveCompactor() async throws {
        let built = Watched()
        let runtime = try runtime(Fixtures.config(), Wire())
        let compactor = LiveCompactor {
            built.add(String(runtime.contextWindow))
            return NoCompaction()
        }
        let log = try SessionLog(id: "live-compactor-\(UUID().uuidString.prefix(8))")
        let envelope = RequestEnvelope(system: "s", tools: [], runtimeContext: nil, runFirstSeq: nil, observes: false)
        _ = await compactor.compact(log, turn: nil, envelope: envelope, reason: .stepBoundary)
        runtime.apply(Fixtures.config(decision: "text"))
        _ = await compactor.compact(log, turn: nil, envelope: envelope, reason: .stepBoundary)
        #expect(built.all == ["1000000", "200000"])
    }
}
