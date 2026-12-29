import AgentCore
import Foundation
import Provider
import Testing
@testable import Vela

@Suite("模型这段装配")
@MainActor
struct ModelAssemblyTests {
    private let temp = TempDefaults()
    private let keychain = MemoryKeychain()
    private let wire = Wire()
    private let request = ModelRequest(system: "s", items: [.user("hi")])

    private final class Watched: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        var all: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }

    private struct FixedTools: ToolExecuting {
        var specs: [ToolSpec] { ["click", "look"].map { ToolSpec(name: $0, description: "", parameters: []) } }
        func execute(_ call: ToolCall) async throws -> ToolResult { .success(call.name) }
    }

    private func assemble(_ config: ModelConfig?, environment: String? = "sk-z",
                          watched: Watched = Watched(), wrapped: Watched = Watched()) throws -> ModelAssembly {
        if let config { try ModelConfigStore(defaults: temp.defaults).save(config) }
        let keys = try Fixtures.resolver(keychain, environment: environment)
        return ModelAssembly(defaults: temp.defaults, keys: keys, transport: wire.transport,
                             watch: { watched.add($0) }, wrapping: {
                                 wrapped.add("wrapped")
                                 return $0
                             })
    }

    @Test("保存后:拿着的决策模型换了、标题栏分母跟着换、客户端都套着、看图工具跟着出现和消失")
    func save() async throws {
        let wrapped = Watched(), windows = Watched()
        let assembly = try assemble(Fixtures.config(vision: .off), wrapped: wrapped)
        let brain = assembly.brain
        let tools = assembly.gated(FixedTools())
        let settings = assembly.settings(announce: { _ in }, changed: {
            windows.add("\($0.contextWindow) \($0.decisionModelName ?? "") \($0.config.decision?.provider ?? "")")
        })
        #expect(tools.specs.map(\.name) == ["click"])
        settings.setDecision(ModelRef(provider: "z", model: "text"))
        settings.setVision(Fixtures.eyes)
        _ = try await brain.complete(request)
        #expect(wire.drain().map(\.model) == ["text"])
        #expect(windows.all == ["200000 text z", "200000 text z"])
        #expect(tools.specs.map(\.name) == ["click", "look"])
        #expect(wrapped.all.count >= 3)
    }

    @Test("MCP 的 ${ZAI_API_KEY}:默认来源上第一个有 key 的供应商,没有才用旧条目 / 环境变量;都盯上")
    func zaiKey() throws {
        var config = Fixtures.config()
        config.providers[0].usesOriginKey = nil
        try ModelKeyStore(store: keychain).save("sk-own", for: .default, provider: "z")
        let watched = Watched()
        #expect(try assemble(config, watched: watched).zaiKey == "sk-own")
        #expect(watched.all.contains("sk-own") && watched.all.contains("sk-z"))
        try ModelKeyStore(store: keychain).delete(for: .default, provider: "z")
        #expect(try assemble(config).zaiKey == "sk-z")
    }

    @Test("没有旧设置也没有配置:什么都没有")
    func empty() throws {
        let assembly = try assemble(nil, environment: nil)
        #expect(assembly.zaiKey == nil && assembly.decisionModelName == nil && assembly.problems.isEmpty)
    }
}
