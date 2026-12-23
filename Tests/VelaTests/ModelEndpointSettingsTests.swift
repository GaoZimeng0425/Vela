import Foundation
import Provider
import Testing
@testable import Vela

@Suite("设置页:接口地址与 key")
@MainActor
struct ModelEndpointSettingsTests {
    private final class Saved { var values: [String] = [] }

    private func keyField(_ keychain: MemoryKeychain, environment: String? = nil) -> ModelKeyFieldModel {
        ModelKeyFieldModel(resolver: ModelKeyResolver(keys: ModelKeyStore(store: keychain),
                                                      takeEnvironmentKey: { environment }))
    }

    private func address(_ stored: String, _ saved: Saved) -> ModelAddressFieldModel {
        ModelAddressFieldModel(stored: stored, emptyMeaning: "默认的智谱地址") { saved.values.append($0) }
    }

    @Test("地址:打字不落盘,提交才落盘;key 行跟着已提交的走")
    func commitOnly() {
        let saved = Saved()
        let field = address("", saved)
        field.text = "https://api.example.co"
        field.text = "https://api.example.com/v1"
        #expect(saved.values.isEmpty)
        #expect(field.endpoint(whenEmpty: .default) == .default)
        field.commit()
        #expect(saved.values == ["https://api.example.com/v1"])
        #expect(field.endpoint(whenEmpty: .default)?.origin == "https://api.example.com")
        field.commit()
        #expect(saved.values.count == 1)
        field.text = " "
        field.commit()
        #expect(saved.values.last == "")
        #expect(field.endpoint(whenEmpty: .default) == .default)
        #expect(field.endpoint(whenEmpty: nil) == nil)
    }

    @Test("地址改了还没提交、或提交了但非法时算「没确认」:这时不让存 key,免得存给旧地址")
    func pendingAddress() {
        let field = address("https://api.example.com/v1", Saved())
        #expect(!field.isPending)
        field.text = "https://other.example.com/v1"
        #expect(field.isPending)
        field.commit()
        #expect(!field.isPending)
        field.text = "http://other.example.com"
        field.commit()
        #expect(field.isPending)
    }

    @Test("地址非法:不落盘,写明现在存着、仍在用的是哪个")
    func invalidAddress() throws {
        let saved = Saved()
        let field = address("https://api.example.com/v1", saved)
        field.text = "http://api.example.com"
        field.commit()
        #expect(saved.values.isEmpty)
        #expect(field.endpoint(whenEmpty: .default)?.origin == "https://api.example.com")
        #expect(try #require(field.problem).contains("https://api.example.com/v1"))
        let empty = address("", saved)
        empty.text = "nonsense"
        empty.commit()
        #expect(try #require(empty.problem).contains("默认的智谱地址"))
        empty.text = ""
        empty.commit()
        #expect(empty.problem == nil)
    }

    @Test("存着的地址本身非法:说明白,不当成默认")
    func storedInvalid() {
        let field = address("http://api.example.com", Saved())
        #expect(field.problem != nil)
        #expect(field.endpoint(whenEmpty: .default) == nil)
    }

    @Test("钥匙串里存了 key、环境变量还在:只在默认智谱来源提示可以删")
    func leftoverEnvironmentKey() throws {
        let keychain = MemoryKeychain()
        let field = keyField(keychain, environment: "sk-env")
        field.show(.default)
        #expect(!field.hasLeftoverEnvironmentKey)
        field.draft = "sk-new"
        field.save()
        #expect(field.hasLeftoverEnvironmentKey)
        field.show(try ModelEndpoint.parse("https://api.example.com/v1").get())
        field.draft = "sk-other"
        field.save()
        #expect(!field.hasLeftoverEnvironmentKey)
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
