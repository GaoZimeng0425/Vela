import Foundation
import AgentCore

/// Brain 模块错误。description 面向用户可读(面板直接展示)。
public enum ModelError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError, ModelFailureCarrying {
    /// 没配 API key(env ZAI_API_KEY 或 ~/.zshrc 里的 export 都没有)
    case noAPIKey
    /// 网络/传输层失败
    case transportFailed(String)
    /// 请求超时(不重试:再等一轮只会让用户等两倍)
    case timedOut
    /// API 返回了非 2xx。`retryAfter`:服务器在响应头里要求等多久再试(没给为 nil)
    case http(Int, String, retryAfter: Duration? = nil)
    /// 响应体解析失败(非 JSON / 结构不符 / 既无文本也无工具调用)
    case badResponse(String)

    public var description: String {
        switch self {
        case .noAPIKey:
            return "未配置 GLM API Key(需要环境变量 ZAI_API_KEY,或在 ~/.zshrc 里 export)"
        case .transportFailed(let why):
            return "连接模型失败:\(why)"
        case .timedOut:
            return "模型响应超时"
        case .http(let code, let body, _):
            let brief = String(body.prefix(120)).replacingOccurrences(of: "\n", with: " ")
            return "模型返回 HTTP \(code):\(brief)"
        case .badResponse(let why):
            return "模型响应无法解析:\(why)"
        }
    }

    public var errorDescription: String? { description }

    /// 中立分类(ADR-0026 4.1):重试挂钩只认它。这里只翻译,不改变抛出的错本身
    public var modelFailure: ModelFailure {
        switch self {
        case .noAPIKey: return ModelFailure(kind: .rejected)
        case .transportFailed: return ModelFailure(kind: .network)
        case .timedOut: return ModelFailure(kind: .timedOut)
        case .http(let code, _, let retryAfter):
            let kind: ModelFailure.Kind = code >= 500 ? .server : code == 429 ? .rateLimited : .rejected
            return ModelFailure(kind: kind, retryAfter: retryAfter)
        case .badResponse("既无文本也无工具调用"): return ModelFailure(kind: .emptyReply)
        case .badResponse: return ModelFailure(kind: .rejected)
        }
    }

    /// 值得重试一次的错误:瞬时网络故障、5xx、429。4xx(key 错/参数错)与超时重试无意义。
    var isRetryable: Bool {
        switch self {
        case .transportFailed: return true
        case .http(let code, _, _): return code >= 500 || code == 429
        case .noAPIKey, .timedOut, .badResponse: return false
        }
    }
}

/// 无 API key 的占位模型:一用就报可读错误(不静默不可用)。
public struct UnconfiguredModel: LanguageModel {
    public init() {}

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ModelError.noAPIKey) }
    }
}
