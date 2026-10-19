import Foundation
import AgentCore

/// Brain 模块错误。description 面向用户可读(面板直接展示)。
public enum ModelError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    /// 没配 API key(env ZAI_API_KEY 或 ~/.zshrc 里的 export 都没有)
    case noAPIKey
    /// 网络/传输层失败
    case transportFailed(String)
    /// API 返回了非 2xx
    case http(Int, String)
    /// 响应体解析失败(非 JSON / 结构不符 / 既无文本也无工具调用)
    case badResponse(String)

    public var description: String {
        switch self {
        case .noAPIKey:
            return "未配置 GLM API Key(需要环境变量 ZAI_API_KEY,或在 ~/.zshrc 里 export)"
        case .transportFailed(let why):
            return "连接模型失败:\(why)"
        case .http(let code, let body):
            let brief = String(body.prefix(120)).replacingOccurrences(of: "\n", with: " ")
            return "模型返回 HTTP \(code):\(brief)"
        case .badResponse(let why):
            return "模型响应无法解析:\(why)"
        }
    }

    public var errorDescription: String? { description }
}

/// 无 API key 的占位模型:一用就报可读错误(不静默不可用)。
public struct UnconfiguredModel: LanguageModel {
    public init() {}

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ModelError.noAPIKey) }
    }
}
