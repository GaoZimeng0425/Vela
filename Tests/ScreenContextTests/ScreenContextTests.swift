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
