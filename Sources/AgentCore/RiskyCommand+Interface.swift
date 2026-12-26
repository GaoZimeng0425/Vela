import Foundation

/// 界面脚本(osascript、JXA、System Events)里的高危:发送、删除、付款、清空废纸篓、关机重启注销
extension RiskyCommand {
    private static let scriptVerbs: [(CommandRisk, String)] = [
        (.send, #"\bsend\b"#),
        (.delete, #"\bdelete\b|empty\s*(the\s+)?trash|\bmove\b[^\n]*\bto\s+(the\s+)?trash"#),
        (.system, #"shut\s*down|\brestart\b|log\s*out|with\s+administrator\s+privileges"#),
        // 在别的应用里按回车 = 把框里的东西发出去
        (.send, #"\bkeystroke\s+\(?\s*(("[^"\n]*"|\([^()\n]*\)|\w+)\s*&\s*)*(return|enter|linefeed)\b|key\s*code\s*[({]?\s*(36|76)\b"#),
        // 只给坐标的点击:点到什么看不出来
        (.opaque, #"\bclick\s+at\s*\{"#),
    ]

    /// 只在真的起了 osascript 时认:`rg delete x.scpt` 只是在找字
    static func interfaceRisks(_ command: String, _ segments: [CommandSegment]) -> Set<CommandRisk> {
        guard segments.contains(where: { $0.program == "osascript" }) else { return [] }
        let plain = command.replacingOccurrences(of: "\\", with: "")
        func matches(_ pattern: String) -> Bool {
            plain.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        var risks = Set(scriptVerbs.filter { matches($0.1) }.map(\.0))
        // 点按钮的脚本:引号里的名字照按钮名认
        guard matches(#"\bclick\b|axpress|perform\s*action"#) else { return risks }
        for name in quotedNames(in: command) {
            switch DangerWords.kind(of: name) {
            case .send: risks.insert(.send)
            case .delete: risks.insert(.delete)
            case .pay: risks.insert(.pay)
            case nil: break
            }
        }
        return risks
    }

    /// 脚本里引号括着的名字(按钮名、应用名),去掉引号。整段包在双引号里时里面写的是 `\"名字\"`,
    /// 去掉反斜杠后引号会配错,所以原文里的转义引号另配一遍
    static func quotedNames(in command: String) -> [String] {
        let plain = command.replacingOccurrences(of: "\\", with: "")
        let inPlain = [#""[^"\n]*""#, #"'[^'\n]*'"#].flatMap { quotedStrings($0, in: plain) }.map(String.init)
        let escaped = quotedStrings(#"\\"[^"\\\n]*\\""#, in: command).map { $0.replacingOccurrences(of: "\\", with: "") }
        return (inPlain + escaped).map { String($0.dropFirst().dropLast()) }
    }

    private static func quotedStrings(_ pattern: String, in text: String) -> [Substring] {
        var found: [Substring] = []
        var rest = Substring(text)
        while let range = rest.range(of: pattern, options: .regularExpression) {
            found.append(rest[range])
            rest = rest[range.upperBound...]
        }
        return found
    }
}
