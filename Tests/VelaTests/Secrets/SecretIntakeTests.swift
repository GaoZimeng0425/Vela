import AgentCore
import Foundation
import Memory
import SecretVault
import Testing
import TestTempRoot
@testable import EventCore
@testable import Vela

/// 用户打的密钥经事件总线到 agent 手里还用得上(ADR-0040):总线投递的是从日志库读回的那份,
/// 所以换引用要赶在落库之前——落库时的抹除只剩兜底
@Suite("密钥过事件总线", .timeLimit(.minutes(5)))
struct SecretIntakeTests {
    private static let token = "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUv"

    private actor Inbox: EventNode {
        nonisolated let id = TaskRouteRules.mainNodeID
        private(set) var events: [SubscriberEvent] = []
        func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws { events.append(event) }

        /// 等到收满 `count` 条,最多 60 秒
        func received(_ count: Int) async -> [SubscriberEvent] {
            for _ in 0..<6000 where events.count < count { try? await Task.sleep(for: .milliseconds(10)) }
            return events
        }
    }

    private func typed(_ id: String, _ text: String) -> SourceEvent {
        SourceEvent(id: id, type: "input.typed", summary: text, body: .object(["text": .string(text), "more": .array([.string(text)])]))
    }

    @Test("agent 收到的是引用,执行时填得回原值;盘上没有真值")
    func reachesTheAgentAsReference() async throws {
        let file = TestTempRoot.url.appending(path: "secret-intake-\(UUID().uuidString).sqlite")
        let masker = SecretMasker(vault: InMemoryVault())
        let hub = EventHub(store: try EventStore(url: file, textRedactor: SecretRedactor.redact), routes: BuiltinRoutes.table,
                           preparing: { await masker.mask($0) })
        let inbox = Inbox()
        await hub.connect(inbox)
        await hub.receive(typed("a", "用这个 key 调一下接口:\(Self.token)"), from: "keyboard")

        let event = try #require(await inbox.received(1).first)
        #expect(event.summary == "用这个 key 调一下接口:⟦secret:1⟧")
        #expect(event.body == .object(["text": .string("用这个 key 调一下接口:⟦secret:1⟧"),
                                       "more": .array([.string("用这个 key 调一下接口:⟦secret:1⟧")])]))
        #expect(await masker.value(of: try #require(SecretRef(id: 1))) == Self.token)
        for suffix in ["", "-wal"] {
            let bytes = (try? Data(contentsOf: URL(filePath: file.path + suffix))) ?? Data()
            #expect(bytes.range(of: Data(Self.token.utf8)) == nil)
        }
    }

    @Test("先到的换得慢,后到的也不插到它前面")
    func keepsArrivalOrder() async throws {
        let store = EventStore.inMemory()
        let (started, begin) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table, preparing: { event in
            if event.id == "slow" {
                begin.yield()
                for await _ in gate { break }
            }
            return event
        })
        async let slow = hub.receive(typed("slow", "一"), from: "keyboard")
        for await _ in started { break }
        async let fast = hub.receive(typed("fast", "二"), from: "keyboard")
        try await Task.sleep(for: .milliseconds(50))
        open.yield()
        #expect(await slow?.seq == 1)
        #expect(await fast?.seq == 2)
    }
}
