import Foundation
import Testing
@testable import Vela

/// 模型页两项数字控件(ADR-0026 第 3 节):范围与解析规则。「非法输入不落盘」靠解析把着——
/// 解析不过就没有值可写,落盘的只剩 `NumberField` 里那一行赋值
@Suite("模型页的数字设置", .timeLimit(.minutes(1)))
struct ModelSettingsPageTests {
    @Test("两项的范围:上下文窗口 8000…4000000,单次输出 256…131072;各自的默认值都在范围内")
    func ranges() {
        #expect(ModelPreferences.contextWindowRange == 8_000...4_000_000)
        #expect(ModelPreferences.maxOutputTokensRange == 256...131_072)
        #expect(ModelPreferences.contextWindowRange.contains(ModelPreferences.defaultContextWindow))
        #expect(ModelPreferences.maxOutputTokensRange.contains(ModelPreferences.defaultMaxOutputTokens))
    }

    @Test("解析:范围内的整数才过;空白、带别的字符、小数、负数、超范围都不过")
    func parsing() {
        let window = ModelPreferences.contextWindowRange
        #expect(ModelSettingsPage.parse("1000000", in: window) == 1_000_000)
        #expect(ModelSettingsPage.parse(" 8000 ", in: window) == 8_000)
        #expect(ModelSettingsPage.parse("4000000", in: window) == 4_000_000)
        #expect(ModelSettingsPage.parse("", in: window) == nil)
        #expect(ModelSettingsPage.parse("十万", in: window) == nil)
        #expect(ModelSettingsPage.parse("12k", in: window) == nil)
        #expect(ModelSettingsPage.parse("3.5", in: window) == nil)
        #expect(ModelSettingsPage.parse("-5", in: window) == nil)
        #expect(ModelSettingsPage.parse("7999", in: window) == nil)
        #expect(ModelSettingsPage.parse("4000001", in: window) == nil)
        let output = ModelPreferences.maxOutputTokensRange
        #expect(ModelSettingsPage.parse("256", in: output) == 256)
        #expect(ModelSettingsPage.parse("131072", in: output) == 131_072)
        #expect(ModelSettingsPage.parse("255", in: output) == nil)
        #expect(ModelSettingsPage.parse("131073", in: output) == nil)
    }

    @Test("窗口默认 100 万(用户拍板:glm-5.3-flash 是 100 万)")
    func defaultWindow() {
        #expect(ModelPreferences.defaultContextWindow == 1_000_000)
    }
}
