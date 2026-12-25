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
        // 按 Unicode 标量切:「/」后面跟一个组合记号会并成一个字,按字比认不出,写进路径里却还是分隔
        let last = raw.unicodeScalars.split { $0 == "/" || $0 == "\\" }.last ?? []
        // 冒号在访达里就是「/」
        let visible = String(String.UnicodeScalarView(last.map { $0 == ":" ? "-" : $0 }))
            .filter { InputAttachment.isAcceptable(String($0)) }
        // 开头的点:「..」与隐藏文件
        let trimmed = visible.drop { $0 == "." || $0.isWhitespace }.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, InputAttachment.isAcceptable(trimmed) else {
            return fallback + suffix(for: mimeType)
        }
        let ending = (trimmed as NSString).pathExtension
        guard !ending.isEmpty, ending.utf8.count <= 16 else { return shortened(trimmed, keeping: suffix(for: mimeType)) }
        return shortened((trimmed as NSString).deletingPathExtension, keeping: ".\(ending)")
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
