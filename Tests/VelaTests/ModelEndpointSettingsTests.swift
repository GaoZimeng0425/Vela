import Foundation
import Testing
import Provider
@testable import Vela

@Suite("设置页:接口地址与 key")
@MainActor
struct ModelEndpointSettingsTests {
    private final class Saved { var values: [String] = [] }

    private func keyField(_ keychain: MemoryKeychain, environment: String? = nil) -> ModelKeyFieldModel {
        ModelKeyFieldModel(resolver: ModelKeyResolver(keys: ModelKeyStore(store: keychain),
                                                      takeEnvironmentKey: { environment }))
    }

    @Test("地址:合法的与留空落盘,非法的不落盘并给原因")
    func address() throws {
        let saved = Saved()
        let field = ModelAddressFieldModel(stored: "") { saved.values.append($0) }
        #expect(field.problem == nil)
        field.text = "http://api.example.com"
        #expect(saved.values.isEmpty)
        #expect(field.problem != nil)
        #expect(field.endpoint(whenEmpty: .default) == nil)
        field.text = "https://api.example.com/v1"
        #expect(saved.values == ["https://api.example.com/v1"])
        #expect(field.problem == nil)
        #expect(field.endpoint(whenEmpty: .default)?.origin == "https://api.example.com")
        field.text = " "
        #expect(saved.values.last == "")
        #expect(field.endpoint(whenEmpty: .default) == .default)
        #expect(field.endpoint(whenEmpty: nil) == nil)
    }

    @Test("保存后清空输入框,状态变成已存;删除回到没有")
    func saveAndRemove() throws {
        let keychain = MemoryKeychain()
        let field = keyField(keychain)
        field.show(.default)
        #expect(field.status == .missing)
        field.draft = "  sk-new "
        field.save()
        #expect(field.draft.isEmpty)
        #expect(field.status == .keychain)
        #expect(field.problem == nil)
        field.remove()
        #expect(field.status == .missing)
        #expect(keychain.accounts.isEmpty)
    }

    @Test("非法 key:不存,留着输入并给原因")
    func invalidKey() {
        let keychain = MemoryKeychain()
        let field = keyField(keychain)
        field.show(.default)
        field.draft = "sk a"
        field.save()
        #expect(field.problem != nil)
        #expect(field.draft == "sk a")
        #expect(keychain.accounts.isEmpty)
    }

    @Test("来源变了清掉没存的输入;同来源不清")
    func retarget() throws {
        let field = keyField(MemoryKeychain())
        field.show(.default)
        field.draft = "sk-half"
        field.show(try ModelEndpoint.parse("https://open.bigmodel.cn/other").get())
        #expect(field.draft == "sk-half")
        field.show(try ModelEndpoint.parse("https://api.example.com/v1").get())
        #expect(field.draft.isEmpty)
        field.draft = "sk-half"
        field.show(nil)
        #expect(field.draft.isEmpty)
        field.draft = "sk-x"
        field.save()
        #expect(field.problem != nil)
    }

    @Test("状态:环境变量与读失败分得开")
    func status() {
        let env = keyField(MemoryKeychain(), environment: "sk-env")
        env.show(.default)
        #expect(env.status == .environment)
        let broken = MemoryKeychain()
        broken.readFailure = errSecAuthFailed
        let field = keyField(broken)
        field.show(.default)
        #expect(field.status == .unreadable)
        #expect(field.problem != nil)
    }
}
