import AppKit

/// 大图里一张图的身份:附件自己的位置。收回时落到这儿,同一组里的翻得到
enum AttachmentPlace: Hashable, Sendable {
    /// 草稿里待发的
    case draft(UUID)
    /// 某场对话里某条消息的第几个附件。行号每场从头排,所以带上对话编号
    case message(conversation: String?, message: Int, index: Int)

    /// 翻页范围:同一条消息里的,或草稿里的
    func sharesPages(with other: AttachmentPlace) -> Bool {
        switch (self, other) {
        case (.draft, .draft): true
        case let (.message(conversation, message, _), .message(otherConversation, otherMessage, _)):
            conversation == otherConversation && message == otherMessage
        default: false
        }
    }
}

/// 原图从哪儿取
enum ViewerSource: Hashable, Sendable {
    /// 待发的:附件的原文件
    case draft(URL)
    /// 发出去的:原文件还是当时那份就开原文件,否则开会话目录里存下的那份
    case sent(originalPath: String?, stored: URL, at: Date?)
}

/// 大图里的一张
struct ViewerImage: Equatable {
    let place: AttachmentPlace
    let source: ViewerSource
    /// 图注就是文件名
    let name: String
    /// 原文件的路径(「在访达中显示」用)
    let originalPath: String?
    /// 页面里已经显示着的那张,原图取到之前先顶着
    let thumbnail: NSImage
}
