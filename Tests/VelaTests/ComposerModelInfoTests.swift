import Foundation
import Provider
import Testing
import TestTempRoot
@testable import Vela

/// 模型下拉单的数据(docs/design/chat-window.md「模型选择器」):平铺、同名、搜索、强度的设置与步进
@MainActor
@Suite("模型下拉单的数据")
struct ComposerModelInfoTests {
    private static let config = ModelConfig(providers: [
        ModelProvider(id: "z", name: "智谱", address: ModelEndpoint.defaultText, models: [
            ModelEntry(id: "glm-5.3-flash", seesImages: true, contextWindow: 1, maxOutputTokens: 1),
            ModelEntry(id: "glm-5.3", seesImages: false, contextWindow: 1, maxOutputTokens: 1),
        ]),
        ModelProvider(id: "o", name: "Other 站", address: "https://api.example.com/v1", models: [
            ModelEntry(id: "glm-5.3-flash", seesImages: false, contextWindow: 1, maxOutputTokens: 1),
            ModelEntry(id: "other-model", seesImages: true, contextWindow: 1, maxOutputTokens: 1),
        ]),
    ], decision: ModelRef(provider: "z", model: "glm-5.3"))

    /// 一份自带 UserDefaults 的(用完删掉那个域)
    private func withInfo(_ body: (ComposerModelInfo, UserDefaults) throws -> Void) throws {
        let suite = TestTempRoot.suiteName("model-menu") // 名字落在测试共用的临时目录根里,不进 ~/Library/Preferences
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let info = ComposerModelInfo(defaults: defaults)
        info.update(Self.config)
        try body(info, defaults)
    }

    @Test("平铺、不分供应商:按设置页的次序;同名的才带供应商名,读屏念得出标记与供应商")
    func flatWithAmbiguousNames() throws {
        try withInfo { info, _ in
            #expect(info.models.map(\.ref.model) == ["glm-5.3-flash", "glm-5.3", "glm-5.3-flash", "other-model"])
            #expect(info.models.map(\.isAmbiguous) == [true, false, true, false])
            #expect(info.models.map(\.seesImages) == [true, false, false, true])
            #expect(info.models[0].accessibilityLabel == "glm-5.3-flash,视觉,智谱")
            #expect(info.models[1].accessibilityLabel == "glm-5.3")
            #expect(info.models[3].accessibilityLabel == "other-model,视觉")
            // 没过滤时全列
            #expect(info.rows == info.models)
            // 只有一家的名字不带供应商
            info.update(ModelConfig(providers: [Self.config.providers[0]], decision: Self.config.decision))
            #expect(info.models.allSatisfy { !$0.isAmbiguous && $0.accessibilityLabel.hasPrefix("glm") && !$0.accessibilityLabel.contains("智谱") })
        }
    }

    @Test("搜索:按模型名与供应商名,不分大小写、不理首尾空格;空字全列")
    func search() throws {
        try withInfo { info, _ in
            info.query = " FLASH "
            #expect(info.rows.map(\.ref.provider) == ["z", "o"])
            info.query = "other 站"
            #expect(info.rows.map(\.ref.model) == ["glm-5.3-flash", "other-model"])
            info.query = "zzz"
            #expect(info.rows.isEmpty)
            info.query = "\n"
            #expect(info.rows.count == info.models.count)
        }
    }

    @Test("现在用的是哪一行;选现在的不重复存")
    func picking() throws {
        try withInfo { info, _ in
            var picked: [ModelRef] = []
            info.pickModel = { picked.append($0) }
            #expect(info.isCurrent(info.models[1]))
            info.pick(info.models[1])
            info.pick(info.models[3])
            #expect(picked == [ModelRef(provider: "o", model: "other-model")])
        }
    }

    @Test("强度:设了就存进同一个键、当场跟着变;步进到头不动;不是智谱的模型没有强度")
    func effort() throws {
        try withInfo { info, defaults in
            #expect(info.showsEffort && info.effort == "low" && info.effortIndex == 0)
            info.setEffort("high")
            #expect(defaults.string(forKey: ModelPreferences.effortKey) == "high" && info.effort == "high" && info.effortTitle == "高")
            info.stepEffort(by: -1)
            info.stepEffort(by: -1)
            #expect(info.effort == "low")
            info.stepEffort(by: 1)
            info.stepEffort(by: 1)
            info.stepEffort(by: 1)
            #expect(info.effort == "max" && info.effortIndex == 2 && info.effortTitle == "最大")
            info.update(ModelConfig(providers: Self.config.providers, decision: ModelRef(provider: "o", model: "other-model")))
            #expect(!info.showsEffort && info.effortTitle == nil && info.summary == "other-model")
        }
    }

    @Test("没有模型:提示去设置;一个都没配过与对不上搜索都说得清")
    func hints() throws {
        try withInfo { info, _ in
            info.update(ModelConfig())
            #expect(info.models.isEmpty && info.rows.isEmpty && info.hint == "还没有模型。点开去设置里添加")
        }
    }
}
