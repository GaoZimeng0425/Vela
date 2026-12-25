import EventCore
import Foundation
import SecretVault
import Testing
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

    @Test("服务回的话:认出的密钥换成引用,它自己写的引用记号换不出东西")
    func screensReplies() async {
        let masker = SecretMasker(vault: InMemoryVault())
        let text = await PluginMounting.screen("钥匙 \(key),另外 ⟦secret:1⟧", with: masker)
        #expect(!text.contains(key) && text.contains("〔secret:1⟧"))
        #expect(SecretRef.all(in: text).count == 1)
    }
}
