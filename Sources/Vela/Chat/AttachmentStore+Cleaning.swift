import Foundation
import Session

/// 路径里有会被当成密钥换掉的串时,各站拿到的路径就打不开了(进 hub 换成引用、落盘抹成占位符)。
/// 发出前在附件目录里建一条名字干净的链接指向原文件,往后各处都用这条链接
extension AttachmentStore {
    /// `altered`:这段文字会不会被抹密钥那一层改掉。链接建不出来就抛
    func cleaned(_ attachment: InputAttachment, altered: (String) -> Bool) throws -> InputAttachment {
        guard altered(attachment.path) else { return attachment }
        let original = URL(fileURLWithPath: attachment.path)
        let ending = original.pathExtension
        let name = ending.isEmpty || altered("附件.\(ending)") ? "附件" : "附件.\(ending)"
        let link = try makeDirectory().appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let isDirectory = (try? original.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        // 末尾带 /:find 这类命令不加它不会走进链接
        return InputAttachment(path: isDirectory ? link.path + "/" : link.path, name: attachment.name, kind: attachment.kind)
    }

    /// 一句话的全部附件换干净;换不成的照原样交回(话照发),`notices` 是要告诉用户的话
    func cleanedForSending(_ attachments: [InputAttachment], altered: (String) -> Bool)
        -> (attachments: [InputAttachment], notices: [String]) {
        var notices: [String] = []
        let ready = attachments.map { attachment in
            do {
                return try cleaned(attachment, altered: altered)
            } catch {
                DebugLog.write("附件的干净链接没建成:\(error)")
                notices.append("「\(attachment.name)」的路径里有像密钥的内容,没能换成干净的链接:话照常发了,但 Vela 可能打不开它")
                return attachment
            }
        }
        return (ready, notices)
    }
}
