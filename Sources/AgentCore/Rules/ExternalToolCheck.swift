import Foundation

/// 外来工具(MCP 工具、插件动作)两条规则共用的判法:名字像不像高危、参数能不能上卡
enum ExternalToolCheck {
    /// 参数上不了卡的原因:显示不下或带不可见字符。能上卡是 nil
    static func refusal(of arguments: String, subject: String) -> String? {
        if arguments.count > ScriptCommand.maxCharacters {
            return "\(subject)的参数太长(\(arguments.count) 字,上限 \(ScriptCommand.maxCharacters)),"
                + "放行卡无法完整展示;请拆成几次调用"
        }
        // 换行都是缩进排出来的(字符串里的换行按 JSON 写成 \n 两个字符),查不可见字符时先去掉
        if GateText.hasHiddenCharactersInText(arguments.replacingOccurrences(of: "\n", with: "")) {
            return "\(subject)的参数里有不可见或双向控制字符,放行卡显示会与实际执行不一致,已拒绝"
        }
        return nil
    }

    /// 与 `DangerWords` 对齐,再加改远端、花钱、执行一类。按词头认:`sendmessage`、`deletefile` 这类不分词的也算
    private static let highRiskWords: [String] = [
        "send", "post", "publish", "delete", "remove", "pay", "purchase", "transfer", "checkout", "reply", "forward",
        "submit", "drop", "destroy", "erase", "purge", "trash", "truncate", "uninstall", "merge", "push", "buy",
        "order", "refund", "charge", "subscribe", "unsubscribe", "discard", "execute",
    ]

    /// 以上面的词开头、意思无关的
    private static let lookalikes: Set<String> = ["postgres", "postgresql", "postal", "payload", "dropdown"]

    /// 第一个词是这些的只是在查;带 `and` 的是查完还要做别的(`find_one_and_delete`),不算
    private static let readingVerbs: Set<String> = [
        "get", "list", "read", "search", "find", "fetch", "describe", "count",
    ]

    /// 工具名按 `_`、`-`、驼峰拆词
    static func isHighRisk(_ tool: String) -> Bool {
        let spaced = tool.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: #"([A-Z]+)([A-Z][a-z])"#, with: "$1 $2", options: .regularExpression)
        let words = spaced.lowercased().split { !$0.isLetter }.map(String.init)
        if let first = words.first, readingVerbs.contains(first), !words.contains("and") { return false }
        return words.contains { word in !lookalikes.contains(word) && highRiskWords.contains(where: word.hasPrefix) }
    }
}
