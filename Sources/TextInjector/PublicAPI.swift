import AgentCore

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

extension InjectionOutcome {
    /// 统一效果词表映射(票 A-1)。failed 按投递阶段:
    /// 预检类失败(没目标/无权限/超长)未投递 → rejected;
    /// 通道全败可能已部分上屏 → uncertain(禁盲重试,A-2 再细化)。
    public var actionEffect: ActionEffect {
        switch self {
        case .injectedAX: return .confirmed  // AX 直写带读回校验,假成功已降级;
                                              // 「读不到值」的子集是信任成功(未验证),枚举不分档,A-2 可细化
        case .injectedPaste, .injectedKeystroke: return .delivered
        case .skippedSecureField: return .rejected
        case .failed(let reason):
            switch reason {
            case "no_target", "input_access_denied":
                return .rejected
            case let r where r.hasPrefix("text_too_long"):
                return .rejected
            default:
                return .uncertain
            }
        }
    }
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
