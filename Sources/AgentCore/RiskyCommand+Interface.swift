import Foundation

/// 界面脚本(osascript、JXA、System Events)里的高危:发送、删除、付款、清空废纸篓、关机重启注销
extension RiskyCommand {
    private static let scriptVerbs: [(CommandRisk, String)] = [
        (.send, #"\bsend\b"#),
        (.delete, #"\bdelete\b|empty\s*(the\s+)?trash|\bmove\b[^\n]*\bto\s+(the\s+)?trash"#),
        (.system, #"shut\s*down|\brestart\b|log\s*out"#),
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
        for quoted in [#""[^"\n]*""#, #"'[^'\n]*'"#].flatMap({ quotedStrings($0, in: plain) }) {
            switch DangerWords.kind(of: String(quoted.dropFirst().dropLast())) {
            case .send: risks.insert(.send)
            case .delete: risks.insert(.delete)
            case .pay: risks.insert(.pay)
            case nil: break
            }
        }
        return risks
    }

    static func quotedStrings(_ pattern: String, in text: String) -> [Substring] {
        var found: [Substring] = []
        var rest = Substring(text)
        while let range = rest.range(of: pattern, options: .regularExpression) {
            found.append(rest[range])
            rest = rest[range.upperBound...]
        }
        return found
    }
}
