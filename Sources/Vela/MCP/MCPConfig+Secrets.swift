import Foundation
import MCPServer
import Memory

/// mcp.json 里哪几格是密钥、哪几格已经在钥匙串里(ADR-0040)
extension MCPConfig {
    /// 还是明文的密钥;`names` 给了就只看这几个 server。值里写了 `${变量}` 的不算:真值本来就不在文件里
    func plaintextSecrets(of names: Set<String>? = nil) -> [ConfigSecrets.Slot: String] {
        let fields = servers.filter { names?.contains($0.name) ?? true }.flatMap(\.fields).filter(\.isPlaintextSecret)
        return Dictionary(fields.map { ($0.slot, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    /// 写着记号的那几格
    var storedSlots: Set<ConfigSecrets.Slot> { servers.reduce(into: []) { $0.formUnion($1.storedSlots) } }

    /// 这份配置在钥匙串里用得着的全部:写着记号的,加能网页登录的 server 的登录
    var keptSlots: Set<ConfigSecrets.Slot> { storedSlots.union(servers.compactMap(\.loginSlot)) }

    /// 把这几格的值换成记号
    func marking(_ slots: some Collection<ConfigSecrets.Slot>) -> MCPConfig {
        let slots = Set(slots)
        return MCPConfig(servers: servers.map { $0.marking(slots) })
    }
}

extension MCPServerConfig {
    /// 环境变量或请求头里的一格
    struct Field {
        /// 这几个请求头装的总是凭证,不论前缀
        private static let credentialHeaders: Set<String> = ["authorization", "proxy-authorization", "cookie"]

        let slot: ConfigSecrets.Slot
        let name: String
        let value: String
        let isHeader: Bool
        /// 写成一行的样子,给认密钥的规则看
        private var line: String { isHeader ? "\(name): \(value)" : "\(name)=\(value)" }

        /// 名字或值认得出是密钥(规则与进模型前认密钥的同一套)
        var isPlaintextSecret: Bool {
            guard !value.contains("${"), !value.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            if isHeader, Self.credentialHeaders.contains(name.lowercased()) { return true }
            return SecretRedactor.replacingSecrets(in: line, minimumConfidence: .high) { _ in "" } != line
        }
    }

    var fields: [Field] {
        switch transport {
        case .stdio(_, _, let env):
            env.map { Field(slot: slot($0.key), name: $0.key, value: $0.value, isHeader: false) }
        case .http(_, let headers):
            headers.map { Field(slot: slot($0.key), name: $0.key, value: $0.value, isHeader: true) }
        }
    }

    var storedSlots: Set<ConfigSecrets.Slot> { Set(fields.filter { $0.value == ConfigSecrets.mark }.map(\.slot)) }

    /// 网页登录的令牌存在哪一条;不能网页登录的(本地的、自己写了 Authorization 的)为 nil
    var loginSlot: ConfigSecrets.Slot? { loginOrigin.map { .mcpLogin(server: name, origin: $0) } }

    /// 这个 server 的这一格存在钥匙串的哪一条
    func slot(_ field: String) -> ConfigSecrets.Slot {
        switch transport {
        case .stdio: .mcpVariable(server: name, field: field)
        case .http(let url, _): .mcpHeader(server: name, origin: Self.origin(of: url), field: field)
        }
    }

    fileprivate func marking(_ slots: Set<ConfigSecrets.Slot>) -> MCPServerConfig {
        func marked(_ values: [String: String]) -> [String: String] {
            Dictionary(uniqueKeysWithValues: values.map { ($0.key, slots.contains(slot($0.key)) ? ConfigSecrets.mark : $0.value) })
        }
        let transport: Transport = switch transport {
        case .stdio(let command, let args, let env): .stdio(command: command, args: args, env: marked(env))
        case .http(let url, let headers): .http(url: url, headers: marked(headers))
        }
        return MCPServerConfig(name: name, transport: transport, startupSeconds: startupSeconds)
    }
}
