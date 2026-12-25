import Foundation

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

    public init(path: String, name: String, kind: Kind) {
        self.path = path
        self.name = name
        self.kind = kind
    }
}
