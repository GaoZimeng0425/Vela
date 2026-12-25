import AgentCore
import CommonTools
import EventCore
import Foundation
import Session

/// `input.typed` 事件体里的附件:解出来,把图转成随话带给模型的 JPEG
extension MainAgentPort {
    /// 数组要单独解:`fields` 只留标量。相对路径与认不出的种类不收
    static func attachments(in body: JSON) -> [InputAttachment] {
        guard case .object(let object) = body, case .array(let list)? = object["attachments"] else { return [] }
        return list.compactMap { element in
            guard case .object(let entry) = element else { return nil }
            let values = fields(.object(entry))
            guard let path = values["path"], path.hasPrefix("/"), let name = values["name"],
                  let kind = values["kind"].flatMap(InputAttachment.Kind.init(rawValue:)) else { return nil }
            return InputAttachment(path: path, name: name, kind: kind)
        }
    }

    /// 图在后台挨个转、不并行:解码时整张进内存,几张大图一起解能占到几个 GB。一句最多转历史里带得下的张数
    static func prepared(_ attachments: [InputAttachment], converting: Bool) async -> [PreparedAttachment] {
        guard converting, attachments.contains(where: { $0.kind == .image }) else {
            return attachments.map { PreparedAttachment(attachment: $0) }
        }
        return await Task.detached {
            var images = 0
            return attachments.map { attachment in
                guard attachment.kind == .image else { return PreparedAttachment(attachment: attachment) }
                images += 1
                guard images <= SessionRequestAssembly.userImageLimit else {
                    return PreparedAttachment(attachment: attachment,
                                              problem: "画面没带上:一次最多带 \(SessionRequestAssembly.userImageLimit) 张画面")
                }
                switch ImageFileLoader.jpeg(URL(fileURLWithPath: attachment.path)) {
                case .jpeg(let data): return PreparedAttachment(attachment: attachment, jpeg: data)
                case .failed(let reason): return PreparedAttachment(attachment: attachment, problem: "画面没带上:\(reason)")
                }
            }
        }.value
    }
}
