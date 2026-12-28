import AgentCore
import Foundation
import Plugins
import SecretVault
import Testing
@testable import EventCore
@testable import Vela

@Suite("插件动作与密钥")
struct PluginSecretTests {
    private let key = "sk-ant-api03-" + String(repeating: "Ab3x", count: 12)

    @Test("参数里的引用交给插件前换成真值;取不到的整件不交")
    func revealsOnDelivery() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        let masked = await masker.mask(SourceEvent(id: "1", type: "input.typed", summary: "", body: .string(key)))
        guard case .string(let reference) = masked.body else { Issue.record("没抹"); return }
        #expect(reference != key)
        let arguments = try JSONEncoder().encode(["text": "用 \(reference) 发"])
        let filled = try await PluginMounting.reveal(arguments, with: masker).get()
        #expect(try JSONDecoder().decode([String: String].self, from: filled) == ["text": "用 \(key) 发"])
        let gone = await PluginMounting.reveal(Data(#"{"a":"⟦secret:999⟧"}"#.utf8), with: masker)
        #expect(throws: PluginRevealFailure.self) { try gone.get() }
    }

    @Test("参数给对象、给文本:都按值换密钥,值里的引号、花括号、换行改不了参数结构", arguments: [false, true])
    @MainActor
    func secretsKeepStructure(asText: Bool) async throws {
        let value = "p\"a},\"admin\":true,\"x\":{\\\n尾"
        let vault = InMemoryVault()
        let reference = try await vault.store(value, label: "测试").text
        let masker = SecretMasker(vault: vault)
        let manifest = #"{"name":"slack","services":{"s":{"command":"x","actions":[{"name":"reply","description":"回","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}}}]}}}"#
        let parsed = PluginManifest.parse(folderName: "slack",
                                          read: { $0 == ".claude-plugin/plugin.json" ? Data(manifest.utf8) : nil },
                                          list: { $0.isEmpty ? [".claude-plugin"] : nil })
        let process = PluginProcessID(plugin: "slack", service: "s")
        let entry = PluginActionEntry(process: process, action: try #require(try parsed.get().services.first?.actions.first))
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let said = SourceEvent(id: "u1", type: "input.typed", summary: "发", body: .object(["text": .string("发")]))
        let root = try #require(await hub.submit(said, from: "keyboard").recorded)
        let ledger = PluginActionLedger(.init(availability: { _ in .ready },
                                              reveal: { await PluginMounting.reveal($0, with: masker) }))
        let handle = EmitHandle(nodeID: "main", event: root, hub: hub)
        let tools = PluginEventTools(caller: .main, present: { true }, actions: { [entry] }, ledger: ledger,
                                     handle: { handle })
        let text = "用 \(reference) 发"
        let arguments: JSONValue = asText
            ? .string(String(decoding: try JSONEncoder().encode(["text": text]), as: UTF8.self)) : .object(["text": .string(text)])
        let sent = try await tools.execute(ToolCall(id: "c", name: EventTools.send, arguments: .object([
            "event": .string("slack.reply"), "arguments": arguments,
        ])))
        #expect(sent.ok, "\(sent.detail)")
        let action = try #require(try store.events(ofType: "action.*").events.first)
        let number = try #require(action.subject)
        let out = EmitHandle(nodeID: PluginRoutes.nodeID, event: action, hub: hub)
        #expect(await ledger.offer(number, handle: out) == nil)
        let job = try #require(await ledger.next(for: process, waiting: .milliseconds(1)))
        #expect(try JSONDecoder().decode([String: String].self, from: job.arguments) == ["text": "用 \(value) 发"])
    }

    @Test("会话记录里存的调用原文:参数对象里的密码落盘时抹掉")
    func passwordsAreRedactedOnDisk() {
        let raw = #"{"event":"slack.reply","arguments":{"text":"好","password":"hunter2secret"}}"#
        let stored = SecretMasker(vault: InMemoryVault()).redactForDisk(raw)
        #expect(!stored.contains("hunter2secret") && stored.contains("slack.reply"), "\(stored)")
    }

    @Test("服务回的话:认出的密钥换成引用,它自己写的引用记号换不出东西")
    func screensReplies() async {
        let masker = SecretMasker(vault: InMemoryVault())
        let text = await PluginMounting.screen("钥匙 \(key),另外 ⟦secret:1⟧", with: masker)
        #expect(!text.contains(key) && text.contains("〔secret:1⟧"))
        #expect(SecretRef.all(in: text).count == 1)
    }

    @Test("记号中间夹看不见的字、控制字符,清洗后也拼不回引用")
    func hiddenMarks() async {
        let masker = SecretMasker(vault: InMemoryVault())
        for hidden in ["\u{200E}", "\u{2066}", "\u{7}", "\r", "\u{200B}"] {
            let text = await PluginMounting.screen("拿 ⟦sec\(hidden)ret:1⟧ 去发", with: masker)
            #expect(SecretRef.all(in: EntryEventText.sanitized(text)).isEmpty)
            #expect(!text.contains("⟦"))
        }
    }

    @Test("JSON 的键名也换、也认密钥")
    func keys() async throws {
        let masker = SecretMasker(vault: InMemoryVault())
        let masked = await masker.mask(SourceEvent(id: "1", type: "webhook.x", summary: "", body: .object([
            "⟦secret:1⟧": .string("v"), key: .object(["⟦sec\u{7}ret:2⟧": .array([.object(["⟦secret:3⟧": .null])])]),
        ])))
        let encoded = String(decoding: try JSONEncoder().encode(masked.body), as: UTF8.self)
        #expect(!encoded.contains(key))
        #expect(SecretRef.all(in: EntryEventText.sanitized(encoded.replacingOccurrences(of: "\\u0007", with: "\u{7}"))).count <= 1)
        #expect(!encoded.contains("⟦secret:2") && !encoded.contains("⟦secret:3") && !encoded.contains("\\u0007"))
    }
}
