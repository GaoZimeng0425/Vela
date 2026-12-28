import Foundation

/// 脚本文件里踩中的高危:要看哪些调用、卡上怎么写(ADR-0025 第 9 节,2026-12-28)
extension ScriptRule {
    /// 脚本那几行在命令块里的开头;播报按它数命令有几行
    public static let hitsHeader = "脚本里要留意的("

    /// 问话里每类只说第一处,最多几处
    private static let phrasedLimit = 3
    private static let lineLimit = 160

    /// 哪些调用要先看脚本内容:run_script 的命令(从家目录跑),打进终端的字(不知道在哪个目录)。
    /// 编辑器里打的分不清是代码还是命令,不看
    public static func inspectable(_ call: ToolCall, bundleID: String?) -> (text: String, knowsDirectory: Bool)? {
        switch call.name {
        case "run_script": ScriptCommand.text(of: call).map { ($0, true) }
        case "type_text" where TerminalEnterRule.isShell(bundleID): (typedText(call), false)
        default: nil
        }
    }

    /// 接在问话里:「脚本 clean.sh 第 5 行会删除文件或丢弃改动」
    static func phrases(_ hits: [ScriptInspection.Hit]) -> [String] {
        let firsts = CommandRisk.allCases.compactMap { risk in hits.first { $0.risk == risk } }
        return firsts.prefix(phrasedLimit).compactMap { hit in
            let name = String(printable((hit.path as NSString).lastPathComponent).prefix(GateText.maxNameLength))
            return harm(hit.risk).map { "脚本 \(name) 第 \(hit.line) 行会\($0)" }
        }
    }

    /// 接在命令块后面:哪个文件、第几行、那一行是什么。不占命令自己的字数与行数
    static func listing(_ hits: [ScriptInspection.Hit]) -> String {
        var seen: Set<String> = []
        let rows = hits.filter { seen.insert("\($0.path)\0\($0.line)").inserted }
        guard !rows.isEmpty else { return "" }
        let lines = rows.prefix(ScriptInspection.shownLines).map { hit in
            "\(printable(hit.path)):\(hit.line)  \(excerpt(hit.text))"
        }
        return "\n\n\(hitsHeader)共 \(rows.count) 处):\n" + lines.joined(separator: "\n")
    }

    private static func excerpt(_ line: String) -> String {
        let text = printable(line.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces))
        guard text.count > lineLimit else { return text }
        return "\(text.prefix(lineLimit))…(这一行共 \(text.count) 字)"
    }

    /// 制表符换成空格(手机端当它是看不见的字符)。不可见与双向字符换成 �:脚本里写着它们不该让命令跑不了,也不该让卡面与实际对不上
    private static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar == "\t" ? " " : GateText.hasHiddenCharacters(String(scalar)) ? "\u{FFFD}" : scalar
        }))
    }
}
