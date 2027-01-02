import Foundation

public struct TokenStoreError: LocalizedError, CustomStringConvertible, Sendable {
    public let message: String
    public var description: String { message }
    public var errorDescription: String? { message }
    public init(message: String) {
        self.message = message
    }
}

/// 配对令牌存在哪由组装根决定
public protocol PairingTokenStoring: Sendable {
    /// 现在这一份;还没有就生成一份存好。读不出来要抛错,不能当成没有——新生成一份会让配过对的手机全掉线
    func ensureToken() throws -> String
    /// 换一份新的存好,旧的作废
    func replaceToken() throws -> String
}

/// 存成文件的那一种
public struct FileTokenStore: PairingTokenStoring {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func ensureToken() throws -> String { try TokenStore.ensureToken(at: url) }
    public func replaceToken() throws -> String { try TokenStore.replaceToken(at: url) }
}

/// 鉴权令牌的读写:32 字节随机数的 hex(64 个字符)、文件权限 0600。
/// 路径全部注入(Vela 没有写死的默认路径;令牌文件在 `~/.vela/`,由组装根给 URL)。
/// 机制自 herdr 的 TokenStore.swift 搬来。
public enum TokenStore {
    /// 一份新令牌(还没存)
    public static func newToken() -> String { randomHexToken() }

    /// 读取(或首次生成)令牌;已有文件以文件内容为准(trim)。
    @discardableResult
    public static func ensureToken(at path: URL) throws -> String {
        if let existing = try? String(contentsOf: path, encoding: .utf8),
           !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 文件在、权限却被改宽过:收回 0600(尽力而为,改不动不挡监听)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            return existing.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try write(randomHexToken(), at: path)
    }

    /// 生成新的覆盖写入、返回新令牌(旧的配对全部作废)。
    @discardableResult
    public static func replaceToken(at path: URL) throws -> String {
        try write(randomHexToken(), at: path)
    }

    private static func write(_ token: String, at path: URL) throws -> String {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard FileManager.default.createFile(atPath: path.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw TokenStoreError(message: "令牌写入失败: \(path.path)")
        }
        // 防止被 umask 抬高(对齐 bun 的 write + chmod 两步)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return token
    }
}

/// 32 字节随机数的 hex(64 个字符)。
/// SystemRandomNumberGenerator 在 Apple 平台是 CSPRNG。
func randomHexToken() -> String {
    var rng = SystemRandomNumberGenerator()
    return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
}
