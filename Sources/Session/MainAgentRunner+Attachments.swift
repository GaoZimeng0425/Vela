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
            lines.append(item.attachment.line(problem: problem, isLink: item.isLink))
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

    /// 收下之后要告诉用户的事:哪几张画面没带上(不然只有模型知道);带上了但没有能看图的模型
    func noticePictures(of input: MainAgentInput, in content: [ContentBlock]) {
        let sent = Set(content.compactMap(ChatAttachment.init).filter { $0.image != nil }.map(\.file.path))
        let missing = input.attachments.filter { $0.attachment.kind == .image && !sent.contains($0.attachment.path) }
        if !missing.isEmpty {
            let prefix = "画面没带上:"
            let list = missing.map { item in
                // 转好了却没在消息里的只有一种:没存下
                let reason = item.jpeg != nil ? "图没存下" : item.problem.map { String($0.trimmingPrefix(prefix)) } ?? "没读到"
                return "\(item.attachment.name)(\(reason))"
            }
            feed?.addNotice(prefix + list.joined(separator: "、") + "。话照常发了")
        }
        if !sent.isEmpty, !seesImages() { feed?.addNotice("现在没有配能看图的模型,图的画面模型看不到。话照常发了") }
    }

    // MARK: - 收下之前

    /// 收下要先花时间(转图)的话:先上屏标「待处理」、占住 Esc。这时它还没进收件口,停止与换对话清不到它,
    /// 收的一方比对 `interruptions` 自己放弃
    public func beginPreparing(id: String, text: String, source: ChatFeed.Source, attachments: [InputAttachment]) {
        preparing[id] = feed?.addPreparingInput(text: text, source: source, attachments: attachments) ?? 0
        refreshAnsweringPerson()
    }

    /// 备料完了(收下了或放弃了):临时那一行拿掉
    public func endPreparing(_ id: String) {
        guard let row = preparing.removeValue(forKey: id) else { return }
        feed?.removeLocalRow(row)
        refreshAnsweringPerson()
    }

    /// 备料期间被停止或换了对话:不再收,标「未处理」由用户重说
    public func drop(_ input: MainAgentInput, recordedAt: TimeInterval) {
        _ = remember(input.id)
        showUnprocessed(input, recordedAt: recordedAt)
    }

    /// 停止与换对话时调:备料中的那句不再占 Esc,收的一方看到次数变了会放弃它
    func interrupt() {
        interruptions += 1
        for row in preparing.values { feed?.removeLocalRow(row) }
        preparing = [:]
        refreshAnsweringPerson()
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
