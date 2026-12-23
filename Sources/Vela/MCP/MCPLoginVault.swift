import Foundation
import MCPServer

/// 网页登录换来的令牌存钥匙串(ADR-0018),与配置里的密钥走同一套存取(ConfigSecrets)
struct MCPLoginVault: MCPLoginStoring {
    let secrets: ConfigSecrets

    /// 内容看不懂的按没登录算:重新登录会盖掉它
    func load(for server: MCPServerConfig) throws -> MCPLoginRecord? {
        guard let slot = server.loginSlot, let value = try secrets.value(slot) else { return nil }
        return try? JSONDecoder().decode(MCPLoginRecord.self, from: Data(value.utf8))
    }

    func save(_ record: MCPLoginRecord, for server: MCPServerConfig) throws {
        guard let slot = server.loginSlot else { return }
        let value = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        if case .failure(let failure) = secrets.storing([slot: value], then: { .success(()) }) {
            throw Failure(reason: failure.texts.joined(separator: ";"))
        }
    }

    func delete(for server: MCPServerConfig) throws {
        guard let slot = server.loginSlot else { return }
        do { try secrets.store.delete(account: slot.account) } catch { throw Failure(reason: ModelKeyError.describe(error)) }
    }

    private struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}
