import Foundation
import MCP

// 远程 server 的网页登录(OAuth 2.1;ADR-0018「实施记录:远程 server 的网页登录」)。
// 发现、注册、PKCE、换令牌全用 SDK 的;模块里定的是:只有用户点「登录」才开浏览器、令牌往哪发、出了事怎么说

/// 一次登录换到的东西。存钥匙串的就是它的 JSON;打印时不露令牌
public struct MCPLoginRecord: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String?
    let expiresAt: Date?
    /// 发这个令牌的地址。续期只往这里发:server 后来改口说换了授权服务,也不把续期令牌交过去
    let tokenEndpoint: URL
    /// 动态注册拿到的客户端编号,续期时要用同一个
    let clientID: String

    /// previous:续期时的上一份。授权服务没给新的续期令牌,就是旧的还能用(RFC 6749 第 6 节),SDK 会把它丢掉
    init(_ token: OAuthAccessToken, from tokenEndpoint: URL, replacing previous: MCPLoginRecord? = nil) {
        accessToken = token.value
        refreshToken = token.refreshToken ?? previous?.refreshToken
        expiresAt = token.expiresAt
        self.tokenEndpoint = tokenEndpoint
        clientID = token.clientID ?? previous?.clientID ?? ""
    }

    /// SDK 认的那种写法
    var token: OAuthAccessToken {
        OAuthAccessToken(value: accessToken, tokenType: "Bearer", expiresAt: expiresAt, scopes: [], authorizationServer: nil,
                         refreshToken: refreshToken, clientID: clientID)
    }
}

extension MCPLoginRecord: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "MCPLoginRecord(\(tokenEndpoint.host ?? ""),令牌已遮住)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["tokenEndpoint": tokenEndpoint], displayStyle: .struct) }
}

/// 登录存在哪(组装根给:钥匙串)。按 server 名与地址的来源认:换了主机就取不到
public protocol MCPLoginStoring: Sendable {
    func load(for server: MCPServerConfig) throws -> MCPLoginRecord?
    func save(_ record: MCPLoginRecord, for server: MCPServerConfig) throws
    func delete(for server: MCPServerConfig) throws
}

/// 一个 server 的登录现在怎样
public enum MCPLoginState: Sendable, Equatable {
    /// 用不着:本地的、配置里自己写了 Authorization 的、没登录也连上了的
    case notNeeded
    /// 还没连过,不知道要不要
    case unknown
    /// server 要登录,钥匙串里没有
    case loggedOut
    case loggedIn
}

/// 登录这一路的失败。文字给用户和 agent 看:不带令牌、授权码、state,也不抄授权服务回的原文
public enum MCPLoginError: Error, Equatable, Sendable {
    /// 要用户登录。lapsed:登录过,失效了、续不上
    case required(lapsed: Bool)
    /// 登录时给的权限不够做这一步
    case scopeTooNarrow
    /// 令牌刚换来,server 还是不认
    case rejected
    /// 钥匙串读不出来
    case unreadable(String)
    /// 这次没续成,登录还在(网络断了、授权服务一时坏了)
    case renewalFailed(String)
    /// server 要认证,却找不到它的授权服务
    case noLoginService
    /// 授权服务不让应用自己注册
    case registrationUnsupported
    /// 用户在授权页上拒绝了
    case denied
    /// 回来的 state 不是发出去的那个
    case stateMismatch
    case timedOut
    case cancelled
    case browserNotOpened
    /// 换到了令牌,没存进钥匙串
    case notStored(String)
    /// server 没有要求登录
    case notAsked
    case failed(String)
}

extension MCPLoginError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .required(lapsed: false): "还没登录,要在设置的「Agent 配置」里点它那一行的「登录」"
        case .required(lapsed: true): "登录失效了、续不上,要在设置的「Agent 配置」里重新点它那一行的「登录」"
        case .scopeTooNarrow: "登录时给的权限不够做这一步"
        case .rejected: "令牌刚换来,server 还是不认"
        case .unreadable(let reason): "钥匙串里的登录读不出来:\(reason)"
        case .renewalFailed(let reason): "登录过期了,这次没续成(\(reason)),过一会儿再试"
        case .noLoginService: "server 要认证,但没找到它的授权服务;令牌多半要写在请求头里"
        case .registrationUnsupported: "它的授权服务不让应用自己注册,Vela 还登录不了这种 server"
        case .denied: "你在授权页上拒绝了"
        case .stateMismatch: "授权页回来的校验码对不上,可能不是这次登录发起的,没有采用"
        case .timedOut: "等到时限也没走完授权,再点一次「登录」"
        case .cancelled: "已取消登录"
        case .browserNotOpened: "没能打开浏览器"
        case .notStored(let reason): "令牌换到了,但没存进钥匙串:\(reason)"
        case .notAsked: "server 没有要求登录,不登录也能用"
        case .failed(let reason): "登录没走完:\(reason)"
        }
    }

    /// 给 agent 看的:登录这一步写明要用户来做,免得它自己去点
    var agentText: String {
        guard case .required = self else { return localizedDescription }
        return localizedDescription + "(这一步要用户来做)"
    }

    /// 别处抛来的错换成这里的说法。SDK 的错误描述不照抄:有几种会带上回调地址(含授权码)与 state
    init(_ error: any Error) {
        self = switch error {
        case let known as MCPLoginError: known
        case is CancellationError: .cancelled
        case MCPClientError.timedOut: .timedOut
        case let oauth as OAuthAuthorizationError: Self.explain(oauth)
        case is DecodingError: .failed("授权服务的回话看不懂")
        default: .failed(MCPSession.describe(error))
        }
    }

    private static func explain(_ error: OAuthAuthorizationError) -> MCPLoginError {
        switch error {
        case .missingAuthorizationServer, .metadataDiscoveryFailed, .authorizationServerMetadataDiscoveryFailed: .noLoginService
        case .authorizationResponseMissingState, .authorizationResponseStateMismatch: .stateMismatch
        case .authorizationResponseMissingCode: .failed("授权页回来的地址里没有授权码")
        case .tokenRequestFailed(let status, let code): .failed("授权服务回了 HTTP \(status)" + safeCode(code))
        case .tokenResponseInvalid, .tokenEndpointMissing: .failed("授权服务的回话看不懂")
        case .protectedResourceMismatch: .failed("server 自报的地址和配置里的 url 对不上")
        case .pkceCodeChallengeMethodsMissing, .pkceS256NotSupported: .failed("授权服务不支持 PKCE(S256)")
        case .insecureOAuthEndpoint, .insecureAuthorizationServerEndpoint: .failed("授权服务的地址不是 https")
        case .privateIPAddressBlocked: .failed("授权服务的地址指向内网")
        default: .failed("授权流程中途出错")
        }
    }

    /// OAuth 的错误代号(invalid_grant 这类)。对方写什么都有可能,只认小写字母与下划线
    static func safeCode(_ code: String?) -> String {
        guard let code, (1...40).contains(code.count), code.allSatisfy({ ("a"..."z").contains($0) || $0 == "_" }) else { return "" }
        return "(\(code))"
    }
}
