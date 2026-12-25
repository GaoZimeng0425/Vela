import Foundation

/// 附件服务的数据源(ADR-0036 第 7 节):文件写到哪、名字怎么收拾、是不是图片、缩略图从哪来,都由组装根适配。
/// 传输这一侧(块、字节数、名额、作废)归 ``RemoteAttachmentService``
public protocol RemoteAttachmentSource: Sendable {
    /// 开一个新文件。`name`、`mimeType` 是手机报的,当外来文字处理。没开成的不留东西
    func begin(name: String, mimeType: String) throws -> any RemoteAttachmentFile

    /// 删掉传好却没发出的一件
    func remove(_ stored: RemoteStoredAttachment)

    /// 缩略图的 JPEG。`id` 只认此刻对话列表里的行带的;取不到、解不开为 nil
    func thumbnail(id: String, maxEdge: Int) async -> Data?
}

/// 正在写的一个文件。一次上传一个,只在收它的那个任务里用
public protocol RemoteAttachmentFile: AnyObject {
    func write(_ chunk: Data) throws
    /// 写完了:收好文件,按内容认种类
    func finish() throws -> RemoteStoredAttachment
    /// 不要了:删干净。写完之后也可以调
    func discard()
}

/// 传好的一件
public struct RemoteStoredAttachment: Sendable, Equatable {
    public let file: URL
    /// 收拾过的名字
    public let name: String
    public let isImage: Bool

    public init(file: URL, name: String, isImage: Bool) {
        self.file = file
        self.name = name
        self.isImage = isImage
    }
}

/// 各样上限。数值写在契约里(`attachments.proto` 的注释),两端各一份;测试里换小
public struct RemoteUploadLimits: Sendable {
    /// 一句话最多带几个
    public var perMessage = 10
    public var chunkBytes = 256 * 1_024
    public var fileBytes: Int64 = 50 * 1_024 * 1_024
    /// 全机同时在传几个
    public var running = 3
    /// 传好没发的加上在传的,合计几个、多少字节
    public var heldFiles = 20
    public var heldBytes: Int64 = 200 * 1_024 * 1_024
    /// 传好没发的留多久(秒)
    public var retention: TimeInterval = 2 * 3_600
    /// 多久没有新的一块就断;一件最多传多久
    public var idle: Duration = .seconds(30)
    public var total: Duration = .seconds(15 * 60)
    /// 同时在取几张缩略图
    public var thumbnails = 16
    /// 缩略图长边:没说的按这个;最多到这个
    public var defaultEdge = 512
    public var maxEdge = 2_048

    public init() {}
}
