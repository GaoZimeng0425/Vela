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

    /// 踩中的与没看完的合起来是哪几类:没看完按「看不清」问
    static func risks(_ scripts: ScriptInspection) -> Set<CommandRisk> {
        Set(scripts.hits.map(\.risk)).union(scripts.unread.isEmpty ? [] : [.opaque])
    }

    /// 接在问话里:「脚本「clean.sh」第 5 行会删除文件或丢弃改动」「脚本「x.sh」内容没能看完」
    static func phrases(_ scripts: ScriptInspection) -> [String] {
        let firsts = CommandRisk.allCases.compactMap { risk in scripts.hits.first { $0.risk == risk } }
        var found = firsts.prefix(phrasedLimit).compactMap { hit in
            harm(hit.risk).map { "\(named(hit.path))第 \(hit.line) 行会\($0)" }
        }
        if firsts.count > phrasedLimit, !found.isEmpty { found[found.count - 1] += ",等 \(firsts.count) 类" }
        return found + scripts.unread.prefix(phrasedLimit).map(phrase)
    }

    private static func phrase(_ unread: ScriptInspection.Unread) -> String {
        let script = named(unread.path ?? "")
        return switch unread.why {
        case .tooLong: "\(script)太长,只看了前 \(ScriptInspector.byteLimit / 1024)KB"
        case .tooMany: "要跑的脚本太多,只看了前 \(ScriptInspector.fileLimit) 个"
        case .unfinished: "\(script)内容没能看完"
        case .binary: "\(script)不是文本,看不了内容"
        }
    }

    /// 文件名括起来,名字里自带的「」去掉:文件名里的字不许被当成卡上的话
    private static func named(_ path: String) -> String {
        let name = printable((path as NSString).lastPathComponent).filter { !"「」".contains($0) }
        return "脚本「\(name.prefix(GateText.maxNameLength))」"
    }

    /// 接在命令块后面:哪个文件、第几行、那一行是什么。不占命令自己的字数与行数
    static func listing(_ hits: [ScriptInspection.Hit]) -> String {
        let total = Set(hits.map(\.row)).count
        guard total > 0 else { return "" }
        let lines = ScriptInspection.shownRows(hits).compactMap { row in
            hits.first { $0.row == row }.map { "\(printable($0.path)):\($0.line)  \(excerpt($0.text, $0.risk))" }
        }
        return "\n\n\(hitsHeader)共 \(total) 处):\n" + lines.joined(separator: "\n")
    }

    /// 长行截踩中处附近的一段
    private static func excerpt(_ line: String, _ risk: CommandRisk) -> String {
        let text = printable(line.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces))
        guard text.count > lineLimit else { return text }
        let at = trigger(risk).flatMap { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) }
            .map { text.distance(from: text.startIndex, to: $0.lowerBound) } ?? 0
        let start = max(0, min(at - lineLimit / 4, text.count - lineLimit))
        let shown = text.dropFirst(start).prefix(lineLimit)
        let tail = start + lineLimit < text.count ? "…" : ""
        return "\(start > 0 ? "…" : "")\(shown)\(tail)(这一行共 \(text.count) 字)"
    }

    /// 这一类通常由哪些字引起,只用来挑截哪一段
    private static func trigger(_ risk: CommandRisk) -> String? {
        switch risk {
        case .delete: #"\b(rm|rmdir|unlink|shred|dd|reset|clean|checkout|restore|delete|drop|truncate)\b|rmtree|rimraf|removeItem|send2trash"#
        case .system: #"\b(sudo|doas|launchctl|defaults|chown|chmod|diskutil|shutdown|reboot|crontab)\b"#
        case .remote: #"\b(push|deploy|apply|publish|delete|destroy)\b"#
        case .exfil: #"\b(curl|wget|scp|rsync|ssh|nc|sftp)\b|\.ssh|\.aws|\.env"#
        case .opaque: #"\beval\b|\|\s*(ba|z)?sh\b"#
        case .config: #"mcp\.json|hooks\.json|plugins"#
        default: nil
        }
    }

    /// 制表符换成空格(手机端当它是看不见的字符)。不可见与双向字符换成 �:脚本里写着它们不该让命令跑不了,也不该让卡面与实际对不上
    private static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar == "\t" ? " " : GateText.hasHiddenCharacters(String(scalar)) ? "\u{FFFD}" : scalar
        }))
    }
}
