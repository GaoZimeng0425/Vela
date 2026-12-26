import Foundation
import MCPServer
import SecretVault
import Session

/// 配置文件里的密钥存钥匙串(ADR-0040):`mcp.json`、`triggers.json` 里那一格只写记号 `${keychain}`,真值在这里。
/// 记号不带名字也不带号:一格对应一条,由它在哪个文件、哪一项算出来,没法让这一格去取别格的密钥。
/// 也不进金库发号:模型动手时 `⟦secret:N⟧` 会换成真值,编进号里的话,网页里一句诱导就能把配置里的密钥带走
struct ConfigSecrets: Sendable {
    static let service = "com.gaozimeng.vela.config"
    static let mark = MCPServerConfig.keychainMark

    /// 一格密钥
    enum Slot: Hashable, Sendable {
        case webhook(String)
        /// 按地址的来源存:换了主机就取不到,不会把令牌发给新主机
        case mcpHeader(server: String, origin: String, field: String)
        case mcpVariable(server: String, field: String)
        /// 网页登录换来的令牌(ADR-0018),也按地址的来源存。配置文件里没有它的记号
        case mcpLogin(server: String, origin: String)
        /// 插件的敏感参数(ADR-0045);state.json 里那一格写记号
        case plugin(String, parameter: String)

        var account: String {
            switch self {
            case .webhook(let name): "webhook/\(name)"
            case .mcpHeader(let server, let origin, let field): "mcp/\(server)/header/\(origin)/\(field)"
            case .mcpVariable(let server, let field): "mcp/\(server)/env/\(field)"
            case .mcpLogin(let server, let origin): "mcp/\(server)/login/\(origin)"
            case .plugin(let name, let parameter): "plugin/\(name)/\(parameter)"
            }
        }

        /// 钥匙串访问里看见的名字
        var label: String {
            switch self {
            case .webhook(let name): "Vela Webhook 密钥(\(name))"
            case .mcpHeader(let server, _, let field), .mcpVariable(let server, let field): "Vela MCP 密钥(\(server) 的 \(field))"
            case .mcpLogin(let server, _): "Vela MCP 登录(\(server))"
            case .plugin(let name, let parameter): "Vela 插件参数(\(name):\(parameter))"
            }
        }

        /// 这一格的值里要盯着的:登录那一条是一份 JSON,盯里面的两个令牌
        fileprivate func secrets(in value: String) -> [String] {
            guard case .mcpLogin = self else { return [value] }
            let record = try? JSONDecoder().decode(MCPLoginRecord.self, from: Data(value.utf8))
            return [record?.accessToken, record?.refreshToken].compactMap(\.self)
        }
    }

    let store: any KeychainStoring
    /// 读出来的、存进去的真值都报一声(装配根给:让换密钥那一层盯着它)
    var onValue: @Sendable (String) -> Void = { _ in }

    /// 这一格的真值;钥匙串里没有为 nil,读不出来抛错
    func value(_ slot: Slot) throws -> String? {
        do {
            guard let data = try store.data(forAccount: slot.account) else { return nil }
            let value = String(decoding: data, as: UTF8.self)
            slot.secrets(in: value).forEach(onValue)
            return value
        } catch {
            throw Unreadable(reason: ModelKeyError.describe(error))
        }
    }

    struct Unreadable: LocalizedError, Equatable {
        let reason: String
        var errorDescription: String? { "密钥读不出来:\(reason)" }
    }

    /// 先把真值存进钥匙串、读回来对过,再写文件(`write`):明文只在钥匙串里确实有了之后才从文件里去掉。
    /// 哪一步没成都把钥匙串放回原样,文件还是旧的那份
    func storing<T>(_ values: [Slot: String], then write: () -> Result<T, ConfigFileSaveError>) -> Result<T, ConfigFileSaveError> {
        let touched: Touched
        switch stash(values) {
        case .success(let done): touched = done
        case .failure(let error): return .failure(error)
        }
        let result = write()
        if case .failure = result { restore(touched) }
        return result
    }

    /// 同上,写文件那一步要等(插件的 state.json 归一个 actor 管)
    func storing(_ values: [Slot: String], then write: @Sendable () async throws -> Void) async throws {
        let touched = try stash(values).get()
        do {
            try await write()
        } catch {
            restore(touched)
            throw error
        }
    }

    /// 全删掉;有一格删不掉就把删了的放回去,抛错
    func delete(_ slots: Set<Slot>) throws {
        var touched: Touched = []
        do {
            for slot in slots.sorted(by: { $0.account < $1.account }) {
                guard let before = try store.data(forAccount: slot.account) else { continue }
                try store.delete(account: slot.account)
                touched.append((slot, before))
            }
        } catch {
            restore(touched)
            throw ConfigFileSaveError.unwritable("钥匙串里的密钥没删掉:\(ModelKeyError.describe(error))")
        }
    }

    private typealias Touched = [(slot: Slot, before: Data?)]

    /// 逐格存、读回来对过;哪一格没成,前面的放回原样
    private func stash(_ values: [Slot: String]) -> Result<Touched, ConfigFileSaveError> {
        var touched: Touched = []
        do {
            for (slot, value) in values.sorted(by: { $0.key.account < $1.key.account }) {
                touched.append((slot, try store.data(forAccount: slot.account)))
                try put(Data(value.utf8), in: slot)
                guard try store.data(forAccount: slot.account) == Data(value.utf8) else { throw KeychainError(status: errSecDecode) }
                slot.secrets(in: value).forEach(onValue)
            }
        } catch {
            restore(touched)
            return .failure(.unwritable("密钥没存进钥匙串:\(ModelKeyError.describe(error))"))
        }
        return .success(touched)
    }

    /// 删掉不再用的;删不掉只是多留一条没人读的,不算错
    func forget(_ slots: Set<Slot>) {
        for slot in slots {
            do { try store.delete(account: slot.account) } catch {
                DebugLog.write("钥匙串里的「\(slot.label)」没删掉:\(ModelKeyError.describe(error))")
            }
        }
    }

    private func put(_ data: Data, in slot: Slot) throws {
        try store.upsert(KeychainItem(account: slot.account, label: slot.label, data: data))
    }

    private func restore(_ touched: Touched) {
        for (slot, before) in touched {
            do {
                if let before { try put(before, in: slot) } else { try store.delete(account: slot.account) }
            } catch {
                DebugLog.write("钥匙串里的「\(slot.label)」没放回原样:\(ModelKeyError.describe(error))")
            }
        }
    }
}
