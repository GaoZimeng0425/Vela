import CoreGraphics
import Foundation

/// 缩略图挨个解:一张大图解码要几百 MB,十张一起解会叠起来。actor 的方法里没有挂起点,所以一次只做一张。
/// 解不出的记下,文件没变就不再试(消息气泡每次上屏都来要一遍)
actor ThumbnailLoader {
    static let shared = ThumbnailLoader()

    private let decode: @Sendable (URL, Int) -> CGImage?
    private var refused: Set<String> = []

    init(decode: @escaping @Sendable (URL, Int) -> CGImage? = { AttachmentIntake.thumbnail(of: $0, maxPixel: $1) }) {
        self.decode = decode
    }

    func thumbnail(of url: URL, maxPixel: Int) -> CGImage? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(modified)|\(attributes[.size] as? Int ?? 0)"
        guard !refused.contains(key) else { return nil }
        let image = decode(url, maxPixel)
        if image == nil { refused.insert(key) }
        return image
    }
}
