import Foundation

/// 密钥金库(ADR-0040):统一存取,真值不出金库,文本里只留 `SecretRef` 的引用。
/// 加解密由钥匙串做(`KeychainVault`),Vela 只管存和取;内存实现给测试与没接钥匙串的场合。
public protocol SecretVault: Sendable {
    /// 存一场会话里识别出来的密钥(门 A 的路;跟着会话记录的保留期清)
    func store(_ secret: String, label: String) async throws -> SecretRef

    /// 存长期条目:用户显式配置的模型 key、MCP 令牌、Webhook 密钥(接线批次用)
    func storePermanent(_ secret: String, label: String) async throws -> SecretRef

    /// 取真值;条目已删或不在返回 nil
    func resolve(_ ref: SecretRef) async throws -> String?

    /// 删一条;条目本来就不在也不算错
    func delete(_ ref: SecretRef) async throws

    /// 按类清一批(会话过期清库用):清掉该类全部条目,另一类不动。
    /// 长期条目的整批清空只在弃用迁移时该用,平时的接线不要随手调
    func deleteAll(in scope: SecretScope) async throws
}

/// 条目按来源分两类(ADR-0040 第 3 节第 7 条)
public enum SecretScope: Sendable, CaseIterable {
    /// 一场会话里识别出来的(门 A),跟着会话记录的保留期清
    case session

    /// 用户显式存的长期条目(模型 key、MCP 令牌、Webhook 密钥)
    case permanent
}
