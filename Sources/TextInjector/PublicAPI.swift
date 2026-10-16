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
}

/// 占位实现(I0);I5 替换。
public struct NoopInjector: TextInjecting {
    public init() {}
    public func captureTarget() {}
    public func inject(_ text: String) async -> InjectionOutcome { .failed(reason: "I5 未接线") }
    public func replaceSinceCapture(with text: String) async -> InjectionOutcome { .failed(reason: "I5 未接线") }
}
