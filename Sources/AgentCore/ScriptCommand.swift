import Foundation

/// run_script 的命令:门控与工具共用一套解析(去首尾空白),并保证放行面板能完整、如实地展示它。
public enum ScriptCommand {
    /// 放行卡上放得下的字数上限(更长的拆成几条,或写进脚本文件再跑);MCP 工具的参数用的也是这一个数。
    /// 卡上完整显示、不截断:命令块高过一定高度就在块里滚(StatusSurface 的 GateCardParts)
    public static let maxCharacters = 2_000
    public static let maxLines = 40

    /// 调用里的命令(去首尾空白;缺省 / 全空白 = nil)。
    public static func text(of call: ToolCall) -> String? {
        let command = call.string("command")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return command.isEmpty ? nil : command
    }

    /// 不能放行的原因(nil = 可以展示给用户放行)。
    /// 不可见 / 双向控制字符能让面板上看到的与实际执行的不一致,一律拒绝。
    public static func undisplayableReason(_ command: String) -> String? {
        if command.count > maxCharacters {
            return "命令太长(\(command.count) 字,上限 \(maxCharacters)),放行面板无法完整展示;请拆成几条,或写进脚本文件再执行"
        }
        if command.split(separator: "\n", omittingEmptySubsequences: false).count > maxLines {
            return "命令超过 \(maxLines) 行,放行面板无法完整展示;请写进脚本文件再执行"
        }
        if command.unicodeScalars.contains(where: isHidden) {
            return "命令里有不可见或双向控制字符,面板显示会与实际执行不一致,已拒绝"
        }
        return nil
    }

    /// 格式字符(零宽、双向覆盖等)与除换行 / 制表外的控制字符。
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format: return true
        case .control: return scalar != "\n" && scalar != "\t"
        default: return false
        }
    }
}
