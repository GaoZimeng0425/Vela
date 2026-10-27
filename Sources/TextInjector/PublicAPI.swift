/// TextInjector — 文本注入器。spec §4.5;ADR-0007。
/// 真实现 = `TextInjector`(I5):三级回落 AX 直写(前后校验)→ ⌘V(hidSystemState
/// 配方)→ 逐字符(0xCC),axHostile 跳过 AX、安全字段上报 skippedSecureField。
public enum InjectionOutcome: Sendable, Equatable {
    case injectedAX
    case injectedPaste
    case injectedKeystroke
    case skippedSecureField
    case failed(reason: String)
}

public protocol TextInjecting: Sendable {
    /// 记录当前焦点目标,作为后续增量/替换的锚点
    func captureTarget()
    /// 三级回落注入一段文本(带前后校验防假成功)
    func inject(_ text: String) async -> InjectionOutcome
    /// 听写终稿:删除 captureTarget 以来的注入内容并写入终稿
    func replaceSinceCapture(with text: String) async -> InjectionOutcome
    /// 听写中途上屏:只走 AX 直写(不碰剪贴板、不发键盘事件)。
    /// false = 这个目标不能实时上屏(没有可写元素 / AX 不可信 / 写入失败),
    /// 调用方应改为松手后用 `replaceSinceCapture` 一次输入
    func injectLive(_ text: String) async -> Bool
    /// 同 `injectLive`,但删除 capture 以来的注入内容后写入(部分结果回退时用)
    func replaceLiveSinceCapture(with text: String) async -> Bool
}

/// 占位实现(I0);I5 替换。
public struct NoopInjector: TextInjecting {
    public init() {}
    public func captureTarget() {}
    public func inject(_ text: String) async -> InjectionOutcome { .failed(reason: "I5 未接线") }
    public func replaceSinceCapture(with text: String) async -> InjectionOutcome { .failed(reason: "I5 未接线") }
    public func injectLive(_ text: String) async -> Bool { false }
    public func replaceLiveSinceCapture(with text: String) async -> Bool { false }
}
