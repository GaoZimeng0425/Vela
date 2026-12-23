import Foundation

/// 存取层里 account 的形态:两类条目在 account 上分开(ADR-0040 第 3 节第 7 条),
/// 另有一条计数控条目记上次发出的序号。两个实现的序号都是全库一支、只增不减,
/// 满库清空之后接着往上发——旧对话里留着的引用绝不会指到后来存进来的另一条密钥。
/// 内存实现与钥匙串实现共用,测试也照这个形态核对条目。
enum VaultAccounts {
    /// 计数条目的 account(内容是十进制的上次序号;先写计数再存条目,半路崩掉只会空出一个号)
    static let counter = "counter"

    /// 一类条目的 account 前缀
    static func prefix(_ scope: SecretScope) -> String {
        scope == .session ? "session/" : "permanent/"
    }

    /// 序号 id 在某一类下的 account
    static func account(for scope: SecretScope, id: Int) -> String {
        prefix(scope) + String(id)
    }
}
