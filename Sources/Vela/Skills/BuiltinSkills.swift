/// 出厂 skill 的内容(ADR-0064 第 13 条):只给初始化用(`HomeSeed`),写成 `~/.vela/skills/<名字>.md` 之后与用户的 skill
/// 没有区别。讲 Vela 自己怎么用、怎么配,用户问起来模型照它答、照它改,不用去翻源码。正文里的 JSON 示例、设置页页名、
/// 命令与工具名由 BuiltinSkillTests 对着代码查:改了配置写法或这些名字,这里跟着改
enum BuiltinSkills {
    static let velaHelpName = "vela-help"

    /// 写到盘上的全文
    static var velaHelpFile: String { velaHelpDocument + "\n" }

    /// 出过厂的各版:盘上内容还等于其中某一版(用户没改过),升级时换成现在这版。
    /// 改了正文就在末尾添一行(新的版本号与全文的 SHA-256),同时把 `HomeSeed.version` 提到那个号;旧行不改不删。
    /// 忘了的话 BuiltinSkillTests 会红
    static let velaHelpHistory: [(version: Int, hash: String)] = [
        (1, "9854160d5f1e6765bd8d1f3c23a6fcd548db2a6672e1fcf746ae9529b3858bd9"),
        (2, "bfd77b18115bb488f8eb2c991fbbd3e2c522848b23b8ff2596000da1aaf9ba4c"),
        (3, "79af9fd59eaddc9532e4bfe74b3a721cb1b9bf1201311427326bdaf06f68bd40"),
        (4, "c6d44ca03e14744f449720f4a5213ee6dfb355f26bf2ce8625e37bae1aa7bc1f"),
        (5, "e3d25e1f34d5ff47bc4b14c7bd0c65f11925aa181f9ef1595f75c3d47a6ce4d7"),
        (6, "974e8a0b9510079bd4476c65803413794097bb0bdabc80c871915a45f142a022"),
        (7, "ae8eba159bcf8b633117520f25a07fe29d794b5c7ba61cd2b3ebc2885e739500"),
    ]
}
