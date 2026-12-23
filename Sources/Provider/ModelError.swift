import AgentCore
import Foundation

/// Brain 模块错误。description 面向用户可读(面板直接展示)。
public enum ModelError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError, ModelFailureCarrying {
    /// 这个接口地址没有可用的 API key(钥匙串里没存;默认智谱地址的环境变量与 ~/.zshrc 退路也没有)
    case noAPIKey
    /// 网络/传输层失败
    case transportFailed(String)
    /// 请求超时(不重试:再等一轮只会让用户等两倍)
    case timedOut
    /// API 返回了非 2xx。`retryAfter`:服务器在响应头里要求等多久再试(没给为 nil)
    case http(Int, String, retryAfter: Duration? = nil)
    /// 响应体解析失败(非 JSON / 结构不符)
    case badResponse(String)
    /// 200 的流里既无文字也无工具调用。单列一档:出错分类靠它认,不对文案(ADR-0026 4.1)
    case emptyReply

    public var description: String {
        switch self {
        case .noAPIKey:
            return "还没配好模型:到设置的「模型」页添加供应商并选决策模型"
        case .transportFailed(let why):
            return "连接模型失败:\(why)"
        case .timedOut:
            return "模型响应超时"
        case .http(let code, let body, _):
            return "模型返回 HTTP \(code):\(Self.excerpt(body))"
        case .emptyReply:
            return "模型响应无法解析:既无文本也无工具调用"
        case .badResponse(let why):
            return "模型响应无法解析:\(Self.excerpt(why, limit: 200))"
        }
    }

    public var errorDescription: String? { description }

    /// 服务器原话给人看的样子:按 unicode 标量截断,换行与制表换成空格,其余控制与格式字符去掉
    public static func excerpt(_ text: String, limit: Int = 120) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            guard kept.count < limit else { break }
            if scalar == "\n" || scalar == "\t" {
                kept.append(" ")
            } else if !scalar.isHidden {
                kept.append(scalar)
            }
        }
        return String(kept)
    }

    /// 中立分类(ADR-0026 4.1):重试挂钩只认它。这里只翻译,不改变抛出的错本身
    public var modelFailure: ModelFailure {
        switch self {
        case .noAPIKey: return ModelFailure(kind: .rejected)
        case .transportFailed: return ModelFailure(kind: .network)
        case .timedOut: return ModelFailure(kind: .timedOut)
        case .http(let code, let body, let retryAfter):
            // 429 里有一批是欠费、套餐到期、没权限、用量到顶:重试无用,单归一路(QuotaErrorCodes)
            if code == 429, QuotaErrorCodes.isTerminal(body) { return ModelFailure(kind: .quota) }
            let kind: ModelFailure.Kind = code >= 500 ? .server : code == 429 ? .rateLimited : .rejected
            return ModelFailure(kind: kind, retryAfter: retryAfter)
        case .emptyReply: return ModelFailure(kind: .emptyReply)
        case .badResponse: return ModelFailure(kind: .rejected)
        }
    }

    /// 客户端自己那一次重试认的口径:瞬时网络故障、5xx、429(欠费、到期、没权限、用量到顶的那一批除外)。
    /// 4xx(key 错/参数错)与超时重试无意义。
    /// 与 `modelFailure.isRetryable` 不是一回事:那边是 ADR-0026 4.1 的口径,超时、空响应也算值得重试,归循环层的重试挂钩
    var isRetryable: Bool {
        switch self {
        case .transportFailed: return true
        case .http(let code, let body, _): return code >= 500 || (code == 429 && !QuotaErrorCodes.isTerminal(body))
        case .noAPIKey, .timedOut, .emptyReply, .badResponse: return false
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

extension Unicode.Scalar {
    /// 控制字符、格式字符(含改变书写方向的那些)与行段分隔符
    var isHidden: Bool {
        switch properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}
