import Foundation
import SessionCore

/// 用户随一句话附上的一个文件(对话窗口里选的、拖进来的、粘贴的)。
/// `path` 是绝对路径,指向用户的原文件;没有稳定文件的(粘贴的截图、浏览器里拖来的图)添加时先存进
/// `~/.vela/attachments/`,指向存下的那一份。名字是外来文字:带换行或不可见字符的在添加时就不收
public struct InputAttachment: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        /// 解得开的图片:画面随这句话直接给模型看
        case image
        case file
        case folder
    }

    public let path: String
    /// 显示用的文件名
    public let name: String
    public let kind: Kind
    /// 这件附件的来路(nil = 用户自己加的):`pointing` = 指向的图(ADR-0049),接收侧按它
    /// 与用户附件**分开计数**;事件体里没写这个字段的旧记录解码成 nil,照用户附件算(向后兼容)
    public let origin: String?

    public init(path: String, name: String, kind: Kind, origin: String? = nil) {
        self.path = path
        self.name = name
        self.kind = kind
        self.origin = origin
    }
}

extension InputAttachment {
    /// 指向的图的来路记号(`AttachmentIntake.preparePointing` 写,事件体里带同名小写字段)
    public static let pointingOrigin = "pointing"

    /// 是指向的图(不是用户自己加的附件)
    public var isPointing: Bool { origin == Self.pointingOrigin }
}

/// 备好交给主 Agent 的一个附件:图片的画面已经转成 JPEG
public struct PreparedAttachment: Sendable, Equatable {
    public let attachment: InputAttachment
    public let jpeg: Data?
    /// 画面没带上的原因,写在那一行末尾
    public let problem: String?

    /// 路径是一条指向原件的链接:正文那一行要写明,别让模型当副本改
    public let isLink: Bool

    public init(attachment: InputAttachment, jpeg: Data? = nil, problem: String? = nil, isLink: Bool = false) {
        self.isLink = isLink
        self.attachment = attachment
        self.jpeg = jpeg
        self.problem = problem
    }
}

/// 消息列表里一句话带的一个附件。字段别取名 `text`、`note`、`summary`:投影缓存按键名抹密钥,会被抹掉
public struct ChatAttachment: Sendable, Equatable, Codable {
    public let file: InputAttachment
    /// 会话附件目录里存下的 JPEG 名;nil = 没有画面
    public let image: String?

    public init(file: InputAttachment, image: String?) {
        self.file = file
        self.image = image
    }

    /// 日志里的附件块;别的块为 nil
    public init?(_ block: ContentBlock) {
        guard case .unknown(InputAttachment.blockType, let fields) = block,
              let path = fields["path"]?.stringValue, let name = fields["name"]?.stringValue,
              let kind = fields["kind"]?.stringValue.flatMap(InputAttachment.Kind.init(rawValue:)) else { return nil }
        self.init(file: InputAttachment(path: path, name: name, kind: kind), image: fields["image"]?.stringValue)
    }
}

extension InputAttachment {
    static let blockType = "vela/attachment"

    /// 日志里的附件块。不用 `FileBlock`:它的 `attachmentId` 约定绝不是路径,也表达不了文件夹。
    /// `fields` 里要带 `type`:不认识的块编码时只写 `fields`,漏了读不回来
    func block(image: String?) -> ContentBlock {
        var fields: [String: JSONValue] = ["type": .string(Self.blockType), "path": .string(path),
                                           "name": .string(name), "kind": .string(kind.rawValue)]
        if let image { fields["image"] = .string(image) }
        return .unknown(type: Self.blockType, fields: .object(fields))
    }

    /// 正文里给模型看的那一行:种类与绝对路径
    func line(problem: String?, isLink: Bool = false) -> String {
        let label = switch kind {
        case .image: "图片"
        case .file: "文件"
        case .folder: "文件夹"
        }
        let notes = [isLink ? "这是指向原件的链接,改它就是改原件" : nil, problem].compactMap { $0 }
        return "- \(label) \(path)" + (notes.isEmpty ? "" : "(\(notes.joined(separator: ";")))")
    }
}
