import Foundation
import Testing
@testable import ScreenContext

/// ScreenContext:类型与采集协议的纯逻辑(真采集走 HITL;AX/SCK 真实现不可单测)。
@Suite("ScreenContext")
struct ScreenContextTests {
    @Test("ContextPack 值语义与坐标契约文档字段齐备")
    func packSemantics() {
        let a = ContextPack(frontmostApp: "微信", frontmostBundleID: "com.tencent.xinWeChat",
                            windowTitle: "聊天", screenshotJPEG: Data([1]), capturedAt: 100)
        let b = ContextPack(frontmostApp: "微信", frontmostBundleID: "com.tencent.xinWeChat",
                            windowTitle: "聊天", screenshotJPEG: Data([1]), capturedAt: 100)
        #expect(a == b)
        // 默认参数:降级字段可省
        let minimal = ContextPack(frontmostApp: "X")
        #expect(minimal.frontmostBundleID == "")
        #expect(minimal.screenshotJPEG == nil)
    }

    @Test("Noop 采集器返回预置包(降级/测试装配)")
    @MainActor
    func noopCapturer() async {
        let pack = ContextPack(frontmostApp: "测试", windowTitle: "标题")
        let capturer = NoopContextCapturer(pack: pack)
        let captured = await capturer.capture()
        #expect(captured == pack)
    }
}

/// AX 元素查询纯逻辑:role 互认/过滤匹配/人读描述。
@Suite("AXElementQuery")
struct AXElementQueryTests {
    private func info(role: String, title: String = "", value: String = "", x: Double = 0, y: Double = 0) -> AXElementQuery.ElementInfo {
        AXElementQuery.ElementInfo(role: role, title: title, value: value,
                                   center: CGPoint(x: x, y: y), frameText: "")
    }

    @Test("role 匹配:短名/全名/大小写互认")
    func roleMatching() {
        #expect(AXElementQuery.roleMatches(actual: "AXButton", wanted: "button"))
        #expect(AXElementQuery.roleMatches(actual: "AXButton", wanted: "AXButton"))
        #expect(AXElementQuery.roleMatches(actual: "axtextfield", wanted: "TextField"))
        #expect(!AXElementQuery.roleMatches(actual: "AXButton", wanted: "textfield"))
    }

    @Test("过滤:name 匹配 title 或 value(contains,大小写不敏感)")
    func filterMatching() {
        let btn = info(role: "AXButton", title: "搜索")
        #expect(AXElementQuery.matches(btn, filter: .init(name: "搜")))
        #expect(AXElementQuery.matches(btn, filter: .init(role: "button", name: "搜索")))
        #expect(!AXElementQuery.matches(btn, filter: .init(name: "设置")))

        let field = info(role: "AXTextField", title: "", value: "hello World")
        #expect(AXElementQuery.matches(field, filter: .init(name: "world")))   // 无 title 落到 value
        #expect(AXElementQuery.matches(field, filter: .init(value: "hello")))
        #expect(!AXElementQuery.matches(field, filter: .init(role: "button")))
    }

    @Test("describe:短角色+名称+坐标")
    func describing() {
        let btn = info(role: "AXButton", title: "登录", x: 100.6, y: 50.2)
        #expect(AXElementQuery.describe(btn) == "Button「登录」(100,50)")
    }
}
