import Foundation

/// 钥匙串一条目的内容:存取层与金库之间传递的形态
public struct KeychainItem: Sendable {
    /// account,形态见 `VaultAccounts`
    public let account: String

    /// 用户可读的说明(钥匙串里能看见)
    public let label: String

    /// 密钥本体(UTF-8)
    public let data: Data

    public init(account: String, label: String, data: Data) {
        self.account = account
        self.label = label
        self.data = data
    }
}

/// 对 SecItem* 的最小封装,可注入替身(KeychainVault 的逻辑测试用替身跑;真钥匙串不写单测——
/// 真机首次访问会弹系统授权,验证留给用户在设置里点的时候)。方法是同步的:钥匙串调用都很快,
/// KeychainVault 是 actor,串行执行即可。
public protocol KeychainStoring: Sendable {
    /// 存一条新条目;account 已存在算错(正常流程序号不重复,撞上是异常,不许悄悄覆盖)
    func add(_ item: KeychainItem) throws

    /// 存一条,已存在就覆盖(只给计数控条目用:序号一发出去就要往前走)
    func upsert(_ item: KeychainItem) throws

    /// 这个存取层里的全部 account(计数条目也在内)
    func fetchAccounts() throws -> [String]

    /// 按 account 取内容;不在返回 nil
    func data(forAccount account: String) throws -> Data?

    /// 按 account 删;不在不算错
    func delete(account: String) throws
}

/// SecItem 返回的非零状态码(原样透出,调用方自己决定怎么呈现)
public struct KeychainError: Error, Sendable {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }
}

/// 金库自己的错(与存取层的状态码分开)
public enum VaultError: Error, Sendable {
    /// 计数条目读出来不是 0 或正整数。不归零重来:归零之后新发的号会指到旧对话里已经删掉的那些号上,
    /// 旧引用就指到了另一条密钥(`VaultAccounts` 承诺过不会这样)
    case counterInvalid

    /// 序号发到了 Int 的上限
    case idsExhausted
}
