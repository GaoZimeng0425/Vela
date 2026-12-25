import AgentCore
import Foundation
import SessionCore

/// 用户附上的文件怎么写进一条用户消息:正文里列路径,每个附件一个附件块,读得出的图再加一个标准图片块
/// (AgentCore 只认后者)
extension MainAgentRunner {
    /// 图先存再写正文:存不下的那张没有画面,那一行写明,话照常收
    static func content(of input: MainAgentInput, saving save: (Data, String) throws -> Void) -> [ContentBlock] {
        guard !input.attachments.isEmpty else { return [.text(TextBlock(text: input.text))] }
        var lines = [MainAgentInput.attachmentHeader + ":"]
        var blocks: [ContentBlock] = []
        for (index, item) in input.attachments.enumerated() {
            var problem = item.problem
            var stored: (name: String, bytes: Int)?
            if let jpeg = item.jpeg {
                // 同一条重投同名覆盖,不会存两份
                let name = "\(input.id.replacingOccurrences(of: ":", with: "-"))-\(index + 1).jpg"
                do {
                    try save(jpeg, name)
                    stored = (name, jpeg.count)
                } catch {
                    DebugLog.write("附图没存下(\(input.id) 第 \(index + 1) 个):\(error)")
                    problem = "画面没带上:图没存下"
                }
            }
            lines.append(item.attachment.line(problem: problem))
            blocks.append(item.attachment.block(image: stored?.name))
            if let stored {
                blocks.append(.image(ImageBlock(attachment: ImageAttachmentRef(
                    attachmentId: stored.name, mediaType: "image/jpeg", bytes: stored.bytes, width: 0, height: 0,
                    name: item.attachment.name))))
            }
        }
        let text = input.text + "\n" + EventInputLabel.escape(lines.joined(separator: "\n"))
        return [.text(TextBlock(text: text))] + blocks
    }

    /// 有图却没存下的张数(消息列表要告诉用户,不然只有模型知道)
    static func unsavedImages(of input: MainAgentInput, in content: [ContentBlock]) -> Int {
        input.attachments.filter { $0.jpeg != nil }.count - content.filter { if case .image = $0 { true } else { false } }.count
    }

    /// 换一场对话时把一句话带的图搬过去。搬不动的那张从消息里拿掉、写明去读原文件;话本身与消息 id 不变
    static func moving(_ message: UserMessage, load: (String) -> Data?, save: (Data, String) throws -> Void) -> UserMessage {
        var lost: Set<String> = []
        for case .image(let image) in message.content {
            let name = image.attachment.attachmentId
            do {
                guard let data = load(name) else { throw SessionImagesUnavailable() }
                try save(data, name)
            } catch {
                DebugLog.write("换对话时附图没搬过去(\(message.id) \(name)):\(error)")
                lost.insert(name)
            }
        }
        guard !lost.isEmpty else { return message }
        return UserMessage(id: message.id, content: dropping(lost, from: message.content), source: message.source)
    }

    private static func dropping(_ lost: Set<String>, from content: [ContentBlock]) -> [ContentBlock] {
        let lines = content.compactMap(ChatAttachment.init)
            .filter { $0.image.map(lost.contains) ?? false }
            .map { "- 画面没带过来,要看用 read_image 读:\($0.file.path)" }
        var noted = false
        return content.compactMap { block in
            if case .image(let image) = block, lost.contains(image.attachment.attachmentId) { return nil }
            if let attachment = ChatAttachment(block), attachment.image.map(lost.contains) == true {
                return attachment.file.block(image: nil)
            }
            if case .text(let text) = block, !noted, !lines.isEmpty {
                noted = true
                return .text(TextBlock(text: text.text + "\n" + EventInputLabel.escape(lines.joined(separator: "\n"))))
            }
            return block
        }
    }
}
