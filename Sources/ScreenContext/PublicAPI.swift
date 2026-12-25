import Foundation

/// ScreenContext — 屏幕上下文采集能力(ADR-0001 模块)。
/// 两类产物:`AXSnapshot`(前台窗口语义快照,元素带 ref,`AXSnapshotter` 持有 ref → 元素表供工具操作)
/// 与 `ContextPack`(截图 + 前台信息)。M3 冻结帧管线将来也安家在此。

/// 上下文包(每轮决策前重采——工具执行后屏幕已变,ADR-0011)。
public struct ContextPack: Sendable, Equatable {
    /// 前台应用名(如 "微信")
    public let frontmostApp: String
    /// 前台应用 bundle id(GateKeeper 终端规则用;读不到为空)
    public let frontmostBundleID: String
    /// 前台窗口标题(读不到为空)
    public let windowTitle: String
    /// 整屏截图(JPEG 字节;nil = 无截图权限或采集失败,大脑降级为纯文本决策)。
    /// **坐标契约:图像像素 = 屏幕"点" 1:1**,模型输出的 (x,y) 可直接喂给 click。
    public let screenshotJPEG: Data?
    /// 采集时间(unix 秒;帧龄防护用,评审 I4)
    public let capturedAt: TimeInterval

    public init(
        frontmostApp: String,
        frontmostBundleID: String = "",
        windowTitle: String = "",
        screenshotJPEG: Data? = nil,
        capturedAt: TimeInterval = 0
    ) {
        self.frontmostApp = frontmostApp
        self.frontmostBundleID = frontmostBundleID
        self.windowTitle = windowTitle
        self.screenshotJPEG = screenshotJPEG
        self.capturedAt = capturedAt
    }
}

/// 只截某个应用的结果
public struct AppScreenshot: Sendable, Equatable {
    public let jpeg: Data
    /// false = 那个应用没有在屏窗口,给的是整屏
    public let appOnly: Bool

    public init(jpeg: Data, appOnly: Bool) {
        self.jpeg = jpeg
        self.appOnly = appOnly
    }
}

/// 上下文采集抽象(组装层注入真实现;单测注入假)。
@MainActor
public protocol ScreenContextCapturing: Sendable {
    /// 采集一帧上下文(best-effort:任一字段失败只降级该字段,绝不抛错)。
    func capture() async -> ContextPack
}

/// 空实现(测试/降级用)。
@MainActor
public struct NoopContextCapturer: ScreenContextCapturing {
    private let pack: ContextPack
    public init(pack: ContextPack = ContextPack(frontmostApp: "(无)")) {
        self.pack = pack
    }

    public func capture() async -> ContextPack { pack }
}

/// 空元素表(测试/无快照器装配时的默认值:任何 ref 都查不到)。
public struct EmptyElementTable: ElementResolving {
    public init() {}
    public func element(for ref: String) -> (any UIElementHandle)? { nil }
}
