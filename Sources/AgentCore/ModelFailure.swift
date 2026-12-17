import Foundation

/// 一次模型请求出错的分类(ADR-0026 4.1):客户端给它抛出的错贴上,重试挂钩只认它,不认 HTTP 状态码。
/// 循环不认识任何一家接口的错误写法
public struct ModelFailure: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// 网络错误、连不上
        case network
        /// 5xx
        case server
        /// 429:被限流(欠费、套餐到期、没权限、用量到顶的那一批走 quota)
        case rateLimited
        /// 超时
        case timedOut
        /// 吐了字之后断流、响应流意外结束、推理中途断开
        case streamBroke
        /// 既无文字也无调用
        case emptyReply
        /// 其余 4xx、内容被拦、认不得的响应:不值得重试
        case rejected
        /// 账户或套餐现在用不了这个模型:欠费、套餐到期、没权限、用量到顶(智谱把这些也放在 429 里)。
        /// 重试多少次都没用,等用户去处理
        case quota
        /// 上下文超长:走强制压缩后重发,不算在重试里
        case overflow
        /// 取消
        case cancelled
    }

    public let kind: Kind
    /// 服务器要求等多久再试;没给为 nil
    public let retryAfter: Duration?

    public init(kind: Kind, retryAfter: Duration? = nil) {
        self.kind = kind
        self.retryAfter = retryAfter
    }

    /// 值不值得重试(ADR-0026 4.1):网络错误、5xx、被限流的 429、超时、断流、空响应。
    /// 其余 4xx、账户额度或套餐的问题、取消不算;上下文超长有自己的路(强制压缩后重发一次),也不算在这里
    public var isRetryable: Bool {
        switch kind {
        case .network, .server, .rateLimited, .timedOut, .streamBroke, .emptyReply: true
        case .rejected, .quota, .overflow, .cancelled: false
        }
    }
}

/// 客户端抛出的错带上分类
public protocol ModelFailureCarrying: Error {
    var modelFailure: ModelFailure { get }
}

/// 任何一个错归类:取消、带了分类的照它;其余认不得的按不值得重试
public func modelFailure(of error: any Error) -> ModelFailure {
    if let carrying = error as? ModelFailureCarrying { return carrying.modelFailure }
    if error is CancellationError { return ModelFailure(kind: .cancelled) }
    return ModelFailure(kind: .rejected)
}
