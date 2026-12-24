import Foundation
import Security

/// 真钥匙串的封装(ADR-0040 第 3 节第 1 条):generic password 条目,走普通(文件)钥匙串,service 固定。
/// 不用 data protection 钥匙串(`kSecUseDataProtectionKeychain`):实测 VelaDev 自签证书下 `SecItemAdd` 返回 -34018。
/// 普通钥匙串按签名认程序:苹果签发的证书带开发者团队编号,重新构建后仍认得;自签证书没有,只认某一次构建,
/// 重新构建后读不到(-25293),要用户输密码放行(2026-12-24 在登录钥匙串上实测,所以应用改用苹果开发证书签,ADR-0013)。只做 SecItem 的机械翻译,类别与序号的安排在 `KeychainVault`。
/// 真机首次访问系统会弹一次授权;这个类型不写单测(测试用替身跑 KeychainVault 的逻辑)。
public struct SecItemKeychainStore: KeychainStoring {
    /// 这个金库的 service;别的条目(别的应用、别的用途)不混进来
    public let service: String

    public init(service: String) {
        self.service = service
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service]
    }

    public func add(_ item: KeychainItem) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = item.account
        query[kSecAttrLabel as String] = item.label
        query[kSecValueData as String] = item.data
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func upsert(_ item: KeychainItem) throws {
        let search = baseQuery.merging([kSecAttrAccount as String: item.account]) { _, new in new }
        let update = [kSecAttrLabel as String: item.label, kSecValueData as String: item.data] as CFDictionary
        var status = SecItemUpdate(search as CFDictionary, update)
        if status == errSecItemNotFound {
            var add = search
            add[kSecAttrLabel as String] = item.label
            add[kSecValueData as String] = item.data
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func fetchAccounts() throws -> [String] {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw KeychainError(status: status)
        }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    public func data(forAccount account: String) throws -> Data? {
        var query = baseQuery
        query[kSecAttrAccount as String] = account
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    public func delete(account: String) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = account
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
