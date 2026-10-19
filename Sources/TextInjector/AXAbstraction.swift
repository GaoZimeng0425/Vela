import Foundation

/// AX 元素的最小抽象(单测可替代的缝):真 AXUIElement 调用隔离在薄适配器里,
/// 注入器与通道只依赖本协议 —— in-memory mock 即可驱动全部回落/校验/替换逻辑。
/// 语义对应真 AX 属性:
/// - `valueText` / `setValueText`        ⇔ kAXValue
/// - `selectedText` / `setSelectedText`  ⇔ kAXSelectedText
/// - `setSelectedTextRange`             ⇔ kAXSelectedTextRange
/// - `subroleText`                       ⇔ kAXSubrole(安全字段判定)
/// - `press`                             ⇔ kAXPressAction
internal protocol AXElementing: AnyObject {
    /// kAXValue 读;属性缺失/不可读返回 nil
    func valueText() -> String?
    /// kAXSelectedText 读;无选区返回 nil
    func selectedText() -> String?
    /// kAXSelectedText 写(替换选区/光标处插入);true ⇔ AX .success
    @discardableResult
    func setSelectedText(_ text: String) -> Bool
    /// kAXValue 全量写;true ⇔ AX .success
    @discardableResult
    func setValueText(_ text: String) -> Bool
    /// kAXSelectedTextRange 写(UTF-16 区间);true ⇔ AX .success
    @discardableResult
    func setSelectedTextRange(_ range: NSRange) -> Bool
    /// kAXSubrole 读
    func subroleText() -> String?
    /// kAXPressAction(粘贴前重聚焦渲染进程元素)
    @discardableResult
    func press() -> Bool
}

/// AXUIElement 等 CF 对象非 Sendable。用 opaque box 打包跨并发域;
/// 实际访问只发生在通道( actor )内部,天然串行。
internal final class AXElementBox: @unchecked Sendable {
    let element: any AXElementing
    init(_ element: any AXElementing) { self.element = element }
}

/// 前台 app 身份信息(captureTarget 时采集)。`chromiumFramework` 表示 bundle 内
/// 含 Electron Framework / CEF(Chromium AX 桥,AX 写必假成功)。
internal struct AXAppInfo: Sendable, Equatable {
    let pid: pid_t?
    let bundleID: String?
    let chromiumFramework: Bool
}

/// systemWide → focusedApplication → focusedUIElement 的聚焦树抽象,
/// 外加前台 app 信息与激活等待。真实现包 NSWorkspace + AXUIElement;
/// 单测用 in-memory mock(见 Tests/TextInjectorTests/Support/Mocks.swift)。
internal protocol AXSystemProviding: AnyObject, Sendable {
    func focusedElement() -> AXElementBox?
    func frontmostAppInfo() -> AXAppInfo?
    /// 粘贴通道前置:激活目标 app 并等待其回到前台
    func activateAndWaitFrontmost(pid: pid_t) async -> Bool
}
