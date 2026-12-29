import Foundation
import Session

/// 路径里有会被当成密钥换掉的串时,各站拿到的路径就打不开了(进 hub 换成引用、落盘抹成占位符)。
/// 文件:发出前在附件目录里建一条名字干净的链接指向原件,往后各处都用这条链接。
/// 文件夹不建链接:实测在脚本沙箱里 `rm -rf "链接/"` 会把原文件夹整个删掉
extension AttachmentStore {
    private struct FolderNotLinked: Error {}

    /// `altered`:这段文字会不会被抹密钥那一层改掉。是文件夹、链接建不出来就抛
    func cleaned(_ attachment: InputAttachment, altered: (String) -> Bool) throws -> InputAttachment {
        guard altered(attachment.path) else { return attachment }
        // 不写 isDirectory 的话,URL 会自己去查一次盘
        let original = URL(fileURLWithPath: attachment.path, isDirectory: false)
        // 只看添加时记下的种类(应用包、指向文件夹的链接都记成文件夹):这里在主线程上,
        // 路径在掉线的网络盘上时一查盘界面就卡住
        guard attachment.kind != .folder else { throw FolderNotLinked() }
        let ending = original.pathExtension
        // 名字上看得出这是指向原件的链接(放行卡上只见得到路径)
        let name = ending.isEmpty || altered("原件链接.\(ending)") ? "原件链接" : "原件链接.\(ending)"
        let link = try makeDirectory().appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        return InputAttachment(path: link.path, name: attachment.name, kind: attachment.kind, origin: attachment.origin)
    }

    /// 一句话的全部附件换干净。文件夹不带上;链接建不成的照原样交回(话照发)。`notices` 是要告诉用户的话
    func cleanedForSending(_ attachments: [InputAttachment], altered: (String) -> Bool)
        -> (attachments: [InputAttachment], notices: [String]) {
        var notices: [String] = []
        let ready: [InputAttachment] = attachments.compactMap { attachment in
            do {
                return try cleaned(attachment, altered: altered)
            } catch is FolderNotLinked {
                notices.append("「\(attachment.name)」没带上:路径里有像密钥的一串,改名或换个位置再附")
                return nil
            } catch {
                DebugLog.write("附件的干净链接没建成:\(error)")
                notices.append("「\(attachment.name)」的路径里有像密钥的内容,没能换成干净的链接:话照常发了,但 Vela 可能打不开它")
                return attachment
            }
        }
        return (ready, notices)
    }
}
