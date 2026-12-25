import Foundation
import Session
import UniformTypeIdentifiers

/// 手机报的文件名 → 存盘用的名字(ADR-0036 第 7 节)。是外来文字,只当名字用,写到哪个目录与它无关。
/// 收拾而不是拒收:手机上的照片名多半不是用户起的,也没法当场改名;收拾完的名字会回给手机
enum PhoneAttachmentName {
    static let fallback = "手机传来的文件"
    /// 文件系统一段名字最多 255 字节,留一点余地
    static let maxBytes = 200

    static func clean(_ raw: String, mimeType: String = "") -> String {
        // 先换成标准写法:希腊问号、希腊重音符看着是别的字,系统取文件路径时会换成真的 ; 和反引号。
        // 再按 Unicode 标量切:「/」后面跟一个组合记号会并成一个字,按字比认不出,写进路径里却还是分隔
        let last = raw.precomposedStringWithCanonicalMapping.unicodeScalars.split { $0 == "/" || $0 == "\\" }.last ?? []
        let visible = String(String.UnicodeScalarView(last.map(replaced)))
            .filter { InputAttachment.isAcceptable(String($0)) }
        // 开头的点:「..」与隐藏文件。同样按标量去,连着落单的组合记号一起
        let trimmed = String(visible.unicodeScalars.drop { $0 == "." || $0.properties.isWhitespace || isMark($0) })
            .trimmingCharacters(in: .whitespaces)
        let ending = (trimmed as NSString).pathExtension
        let hasEnding = !ending.isEmpty && ending.utf8.count <= 16
        let suffix = hasEnding ? ".\(ending)" : suffix(for: mimeType)
        let name = shortened(hasEnding ? (trimmed as NSString).deletingPathExtension : trimmed, keeping: suffix)
        // 截短后再查一遍:第一个字就放不下的,截完只剩后缀
        guard let first = name.unicodeScalars.first, first != ".", InputAttachment.isAcceptable(name) else { return fallback + suffix }
        return name
    }

    /// 命令行里有特殊意思的符号:名字是别人起的,主 Agent 拼命令时引号写错就会执行。反斜杠已经当分隔切掉;
    /// 括号不换,「照片 (1).jpg」太常见
    private static let shellMarks: Set<Unicode.Scalar> = ["$", "`", "'", "\"", ";", "&", "|", "<", ">"]

    /// 冒号在访达里就是「/」
    private static func replaced(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        if scalar == ":" { return "-" }
        return shellMarks.contains(scalar) ? "_" : scalar
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        [.nonspacingMark, .spacingMark, .enclosingMark].contains(scalar.properties.generalCategory)
    }

    /// 主名截到放得下,后缀留全
    private static func shortened(_ stem: String, keeping suffix: String) -> String {
        var room = maxBytes - suffix.utf8.count
        let kept = stem.prefix {
            room -= $0.utf8.count
            return room >= 0
        }
        return kept + suffix
    }

    /// 名字没有后缀时,按手机报的类型补一个;认不出就不补
    private static func suffix(for mimeType: String) -> String {
        guard let type = UTType(mimeType: mimeType), type != .data, let ending = type.preferredFilenameExtension else { return "" }
        return ".\(ending)"
    }
}
