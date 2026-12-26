import CryptoKit
import Foundation

extension PluginManifest {
    /// 用户认可的是「要跑什么」:全部 services 与 mcpServers 代入参数之前的命令、参数、环境变量(远程服务是网址与请求头)。
    /// 说明、动作、服务的名字与书写顺序都不算,改了不用重新认可
    public var fingerprint: String {
        let entries = services.map { Self.entry([$0.command] + $0.arguments, $0.environment) }
            + servers.map { server in
                switch server.transport {
                case let .stdio(command, arguments, environment): Self.entry([command] + arguments, environment)
                case let .http(url, headers): Self.entry([url], headers, kind: "http")
                }
            }
        let joined = entries.sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 一项写成一行 JSON:文字里的换行与引号转义过,两项拼不出另一种切法
    private static func entry(_ words: [String], _ variables: [String: String], kind: String = "run") -> String {
        let object: [Any] = [kind, words, variables]
        // 全是文字与文字的字典,写不出 JSON 的情况没有
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
